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

    func testANotificationDuringAnInFlightLookupMakesTheCheckAskAgain() async throws {
        let lookups = LookupCounter(owner: "owner")
        let gate = HoldOnce()
        let center = NotificationCenter()
        let driver = ScriptedDriver(identity: { await gate.pass(); return lookups.next() })
        let transport = try endpoint(driver, owner: "owner", notifications: center)
        let check = Task { try await transport.verifyOwner() }
        await gate.waitUntilHeld()
        center.post(name: .CKAccountChanged, object: nil)
        await gate.release()
        try await check.value
        XCTAssertEqual(lookups.count, 2, "the answer that was out authorizes nothing; the check asked again")
        try await transport.verifyOwner()
        try await transport.verifyOwner()
        XCTAssertEqual(lookups.count, 2, "the settled answer is then reused")
    }

    func testADifferentOwnerAnsweredDuringAnInvalidationStillHolds() async throws {
        let lookups = LookupCounter(owner: "owner")
        let gate = HoldOnce()
        let center = NotificationCenter()
        let driver = ScriptedDriver(identity: { await gate.pass(); return lookups.next() })
        let transport = try endpoint(driver, owner: "owner", notifications: center)
        let check = Task { try await transport.verifyOwner() }
        await gate.waitUntilHeld()
        lookups.owner = "different"
        center.post(name: .CKAccountChanged, object: nil)
        await gate.release()
        await XCTAssertThrowsErrorAsync(try await check.value) { _ in }
        let held = await transport.isQuarantined()
        XCTAssertTrue(held)
    }

    func testANotificationBetweenTheCheckAndTheSendStopsTheWrite() async throws {
        let lookups = LookupCounter(owner: "owner")
        let zone = HoldOnce()
        let center = NotificationCenter()
        let record = try LibraryRecordMapper().record(publication: receipt())
        let driver = ScriptedDriver(send: {
            [.sent(saved: [record], failed: [], deleted: [], failedDeletes: [:]), .sendCompleted]
        }, identity: { lookups.next() }, zone: { await zone.pass() })
        let transport = try endpoint(driver, owner: "owner", notifications: center)
        try await transport.verifyOwner()
        let value = try receipt()
        let write = Task { try await transport.publishPublication(value) }
        await zone.waitUntilHeld() // Past the publication's own owner check, before the send.
        lookups.owner = "different"
        center.post(name: .CKAccountChanged, object: nil)
        await zone.release()
        await XCTAssertThrowsErrorAsync(try await write.value) { _ in }
        let pending = await driver.pending
        let held = await transport.isQuarantined()
        XCTAssertTrue(pending.isEmpty, "nothing may be handed to the engine under the stale lookup")
        XCTAssertTrue(held)
        XCTAssertEqual(lookups.count, 2, "the send asked once more before writing")
    }

    /// The pre-send lookup itself is out when the account changes and comes back naming the old
    /// owner: that answer may predate the switch, so the write is not sent on it.
    func testAStaleSameOwnerAnswerDuringThePreSendCheckDoesNotAuthorizeTheSend() async throws {
        let lookups = LookupCounter(owner: "owner")
        let zone = HoldOnce()
        let preSendLookup = HoldOnce(at: 2)
        let center = NotificationCenter()
        let record = try LibraryRecordMapper().record(publication: receipt())
        let driver = ScriptedDriver(send: {
            [.sent(saved: [record], failed: [], deleted: [], failedDeletes: [:]), .sendCompleted]
        }, identity: {
            let answer = lookups.next() // Answered before the switch, returned after it.
            await preSendLookup.pass()
            return answer
        }, zone: { await zone.pass() })
        let transport = try endpoint(driver, owner: "owner", notifications: center)
        try await transport.verifyOwner()
        let value = try receipt()
        let write = Task { try await transport.publishPublication(value) }
        await zone.waitUntilHeld()
        center.post(name: .CKAccountChanged, object: nil) // Stale: the send must ask first.
        await zone.release()
        await preSendLookup.waitUntilHeld()
        lookups.owner = "different"
        center.post(name: .CKAccountChanged, object: nil)
        await preSendLookup.release()
        await XCTAssertThrowsErrorAsync(try await write.value) { _ in }
        let pending = await driver.pending
        let held = await transport.isQuarantined()
        XCTAssertTrue(pending.isEmpty, "a same-owner answer that was out during the switch must not authorize the send")
        XCTAssertTrue(held, "asking again found the new account")
        XCTAssertEqual(lookups.count, 3)
    }

    func testAWriteWithNoObservedOwnerAsksFirstAndSendsNothingUnderTheOwnerItFinds() async throws {
        let lookups = LookupCounter(owner: "owner")
        let position = try makePosition(device: "mac")
        let saved = try LibraryRecordMapper().record(playback: position, channel: .progress)
        let driver = ScriptedDriver(send: {
            [.sent(saved: [saved], failed: [], deleted: [], failedDeletes: [:]), .sendCompleted]
        }, identity: { lookups.next() })
        let transport = try endpoint(driver, owner: "owner")
        let unverified = await transport.verifiedOwnerToken()
        XCTAssertNil(unverified, "a saved owner is not observed until something checks it")
        await XCTAssertThrowsErrorAsync(try await transport.publish(position, as: .progress)) {
            XCTAssertEqual($0 as? LibraryTransportError, .superseded)
        }
        let pending = await driver.pending
        XCTAssertTrue(pending.isEmpty, "nothing goes out before the account is known")
        XCTAssertEqual(lookups.count, 1)
        try await transport.publish(position, as: .progress)
        let sent = await driver.pending
        XCTAssertEqual(sent.count, 1, "the retry sends under the owner just confirmed")
        XCTAssertEqual(lookups.count, 1)
    }

    func testAClockMovedBackwardsExpiresTheLookup() async throws {
        let lookups = LookupCounter(owner: "owner")
        let now = Clock(Date(timeIntervalSince1970: 1_000_000))
        let transport = try endpoint(try receiptDriver(lookups), owner: "owner")
        await transport.setClock { now.value }
        try await transport.verifyOwner()
        now.advance(-1)
        try await transport.verifyOwner()
        XCTAssertEqual(lookups.count, 2, "a negative age is treated as expired")
    }

    func testALookupIsReusedForFifteenMinutesAtMost() async throws {
        let lookups = LookupCounter(owner: "owner")
        let now = Clock(Date(timeIntervalSince1970: 1_000_000))
        let transport = try endpoint(try receiptDriver(lookups), owner: "owner")
        await transport.setClock { now.value }
        try await transport.verifyOwner()
        now.advance(14 * 60 + 59)
        try await transport.verifyOwner()
        XCTAssertEqual(lookups.count, 1, "reused before 15 minutes")
        now.advance(1)
        try await transport.verifyOwner()
        XCTAssertEqual(lookups.count, 2, "asked again at 15 minutes")
        try await transport.publishPublication(receipt())
        XCTAssertEqual(lookups.count, 2, "the fresh answer covers the next write")
    }

    func testExpiringTheLookupOnActivationCostsOneMoreLookup() async throws {
        let lookups = LookupCounter(owner: "owner")
        let concrete = try endpoint(try receiptDriver(lookups), owner: "owner")
        let transport = concrete
        try await runRounds(transport)
        // Through the protocol and the shared throttle, as the phone's activation calls it.
        let wrapped: any LibraryTransport = ThrottledLibraryTransport(wrapping: concrete, gate: TransportGate())
        await wrapped.expireOwnerLookup()
        let reusable = await transport.hasCurrentOwnerLookup
        XCTAssertFalse(reusable)
        try await runRounds(transport)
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

/// Parks the `at`-th caller until released; every other caller passes straight through.
private actor HoldOnce {
    private let at: Int
    private var calls = 0
    init(at: Int = 1) { self.at = at }
    private var used = false
    private var held = false
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaser: CheckedContinuation<Void, Never>?
    private var released = false

    func pass() async {
        calls += 1
        guard !used, calls == at else { return }
        used = true
        held = true
        heldWaiters.forEach { $0.resume() }
        heldWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { releaser = $0 }
    }

    func waitUntilHeld() async {
        if !held { await withCheckedContinuation { heldWaiters.append($0) } }
    }

    func release() {
        released = true
        releaser?.resume()
        releaser = nil
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Date
    init(_ start: Date) { now = start }
    var value: Date { lock.withLock { now } }
    func advance(_ seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(seconds) } }
}
