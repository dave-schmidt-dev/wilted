import CloudKit
import Foundation
import WiltedCloudKit
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// The current-account lookup (`fetch-user-record-id` against CloudKit) runs once and is reused
/// until something says the account may have changed: an engine account event, an account reset,
/// a rebuilt engine or an authentication error. It used to run on every owner check, so the Mac's
/// 30 s sync round paid one account request each time, and more for every publication receipt.
final class LibraryOwnerLookupCadenceTests: XCTestCase {
    private let rounds = 10

    func testRoundsWithNoAccountSignalLookUpTheAccountOnce() async throws {
        let lookups = LookupCounter(owner: "owner")
        let driver = try receiptDriver(lookups)
        let transport = try endpoint(driver, owner: "owner")
        try await runRounds(transport)
        XCTAssertEqual(lookups.count, 1, "\(rounds) rounds without an account signal must look the account up once")
        let owner = await transport.verifiedOwnerToken()
        XCTAssertEqual(owner, "owner")
    }

    func testAnAccountSignalCausesExactlyOneMoreLookup() async throws {
        let lookups = LookupCounter(owner: "owner")
        let driver = try receiptDriver(lookups)
        let transport = try endpoint(driver, owner: "owner")
        var signals = transport.accountChanges.makeAsyncIterator()
        try await runRounds(transport)
        await driver.emit(.accountChanged(.signIn, identity: .init(currentOwnerToken: "owner")))
        // One confirmation from the first lookup, then the one the event produced.
        for _ in 0..<2 {
            let signal = await signals.next()
            XCTAssertEqual(signal, .ownershipConfirmed)
        }
        try await runRounds(transport)
        XCTAssertEqual(lookups.count, 2, "one account signal must cost exactly one more lookup")
    }

    func testASignalForAnotherAccountStillHoldsAndTheResetLooksUpAgain() async throws {
        let lookups = LookupCounter(owner: "owner")
        let driver = try receiptDriver(lookups)
        let transport = try endpoint(driver, owner: "owner")
        var signals = transport.accountChanges.makeAsyncIterator()
        try await runRounds(transport)
        await driver.emit(.accountChanged(.switchAccounts, identity: .init(currentOwnerToken: "different")))
        var signal = await signals.next()
        while signal == .ownershipConfirmed { signal = await signals.next() }
        XCTAssertEqual(signal, .quarantineRequired(.switchAccounts))
        let held = await transport.isQuarantined()
        XCTAssertTrue(held)
        await XCTAssertThrowsErrorAsync(try await transport.verifyOwner()) {
            XCTAssertEqual($0 as? CloudKitSyncError, .accountChanged)
        }
        await XCTAssertThrowsErrorAsync(try await transport.publishPublication(self.receipt())) { _ in }
        XCTAssertEqual(lookups.count, 1, "a held transport looks nothing up")
        lookups.owner = "different"
        await transport.resetAfterAccountChange()
        try await transport.verifyOwner()
        let owner = await transport.verifiedOwnerToken()
        XCTAssertEqual(owner, "different")
        XCTAssertEqual(lookups.count, 2, "the reviewed reset must look the account up afresh")
    }

    func testTheSystemAccountNotificationCausesExactlyOneMoreLookup() async throws {
        let lookups = LookupCounter(owner: "owner")
        let center = NotificationCenter()
        let transport = try endpoint(try receiptDriver(lookups), owner: "owner", notifications: center)
        try await runRounds(transport)
        center.post(name: .CKAccountChanged, object: nil)
        try await waitForStaleLookup(transport)
        try await runRounds(transport)
        XCTAssertEqual(lookups.count, 2, "one system account notification must cost exactly one more lookup")
    }

    func testASwitchReportedOnlyByTheSystemNotificationHoldsAtTheNextCheck() async throws {
        let lookups = LookupCounter(owner: "owner")
        let center = NotificationCenter()
        let transport = try endpoint(try receiptDriver(lookups), owner: "owner", notifications: center)
        try await runRounds(transport)
        lookups.owner = "different"
        center.post(name: .CKAccountChanged, object: nil)
        try await waitForStaleLookup(transport)
        await XCTAssertThrowsErrorAsync(try await transport.publishPublication(self.receipt())) { _ in }
        let held = await transport.isQuarantined()
        let owner = await transport.verifiedOwnerToken()
        XCTAssertTrue(held, "a different account found after the notification must hold sending")
        XCTAssertNil(owner)
        XCTAssertEqual(lookups.count, 2)
    }

    func testAnAuthenticationErrorForcesAFreshLookup() async throws {
        let lookups = LookupCounter(owner: "owner")
        let failing = SendFailure()
        let record = try LibraryRecordMapper().record(publication: receipt())
        let driver = ScriptedDriver(fetch: { [.stateUpdated(Data("position".utf8)), .fetchCompleted] }, send: {
            if failing.isOn { throw CKError(.notAuthenticated) }
            return [.sent(saved: [record], failed: [], deleted: [], failedDeletes: [:]), .sendCompleted]
        }, identity: { lookups.next() })
        let transport = try endpoint(driver, owner: "owner")
        try await transport.verifyOwner()
        failing.isOn = true
        await XCTAssertThrowsErrorAsync(try await transport.publishPublication(self.receipt())) { _ in }
        failing.isOn = false
        try await runRounds(transport)
        XCTAssertEqual(lookups.count, 2, "an authentication failure must make the next check ask CloudKit again")
    }

    // MARK: - Helpers

    /// One round's worth of owner checks: an explicit check, an incremental library fetch (the
    /// iPhone's state read), a publication read and a publication receipt.
    private func runRounds(_ transport: CloudKitLibraryTransport) async throws {
        for _ in 0..<rounds {
            try await transport.verifyOwner()
            let position = await transport.provisionalFetchToken
            let batch = try await transport.fetchChanges(since: position)
            let owner = await transport.verifiedOwnerToken()
            XCTAssertEqual(batch.provenance?.ownerToken, owner)
            _ = try await transport.readPublication()
            try await transport.publishPublication(receipt())
        }
    }

    private func receipt() throws -> LibraryPublication {
        try LibraryPublication(id: "operation-1", publishedAt: Date(timeIntervalSince1970: 1_000), writerDeviceID: "mac")
    }

    private func receiptDriver(_ lookups: LookupCounter) throws -> ScriptedDriver {
        let record = try LibraryRecordMapper().record(publication: receipt())
        return ScriptedDriver(fetch: { [.stateUpdated(Data("position".utf8)), .fetchCompleted] }, send: {
            [.sent(saved: [record], failed: [], deleted: [], failedDeletes: [:]), .sendCompleted]
        }, identity: { lookups.next() })
    }

    private func waitForStaleLookup(_ transport: CloudKitLibraryTransport) async throws {
        for _ in 0..<500 where await transport.hasCurrentOwnerLookup { try await Task.sleep(for: .milliseconds(1)) }
        let stale = await !transport.hasCurrentOwnerLookup
        XCTAssertTrue(stale, "the notification must mark the lookup stale")
    }

    private func endpoint(_ driver: ScriptedDriver, owner: String,
                          notifications: NotificationCenter = NotificationCenter()) throws -> CloudKitLibraryTransport {
        try CloudKitLibraryTransport(deviceID: "mac", isLibraryWriter: true, driver: driver,
                                     driverFactory: { _ in ScriptedDriver() }, outbox: CloudKitLibraryOutbox(),
                                     knownOwnerToken: owner, accountNotifications: notifications)
    }
}

/// Counts account lookups and answers with the account currently signed in.
private final class LookupCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var current: String?
    init(owner: String?) { current = owner }
    var count: Int { lock.withLock { calls } }
    var owner: String? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
    func next() -> CloudKitAccountIdentity {
        lock.withLock {
            calls += 1
            return .init(currentOwnerToken: current)
        }
    }
}

private final class SendFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isOn: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
