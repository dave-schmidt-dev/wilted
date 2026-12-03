import Foundation
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer
import XCTest
@testable import WiltedMac

/// Counts the bulletin sends that reach the server and can refuse them; the rest passes through.
private struct BulletinCountingTransport: LibraryTransport {
    let inner: InMemoryLibraryTransport
    let sends: BulletinSendLog

    func publishBulletins(_ bulletins: LibraryBulletins) async throws {
        if sends.arrive() { throw RoundSendTestError.refused }
        try await inner.publishBulletins(bulletins)
    }
    func fetchBulletins() async throws -> LibraryBulletins? { try await inner.fetchBulletins() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        try await inner.fetchChanges(since: token)
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await inner.push(changes: changes) }
    func publishStats(_ stats: LibraryStats) async throws { try await inner.publishStats(stats) }
    func readStats() async throws -> LibraryStats? { try await inner.readStats() }
    func send(intent: LibraryIntent) async throws { try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        try await inner.publish(record, as: channel)
    }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await inner.fetchDeviceRecords() }
    func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult { try await inner.poll(options) }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws { try await inner.commitFetchedState(token) }
    func commitSentState(_ token: LibraryChangeToken?) async throws { try await inner.commitSentState(token) }
}

private enum RoundSendTestError: Error, Equatable { case refused }

private final class BulletinSendLog: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived = 0
    private var refuses = false

    var count: Int { lock.withLock { arrived } }
    func refuseSends() { lock.withLock { refuses = true } }
    /// Records one send that reached the server; returns whether the server refuses it.
    func arrive() -> Bool {
        lock.withLock {
            arrived += 1
            return refuses
        }
    }
}

/// What one waiting caller got back, written when its call returned or threw.
@MainActor
private final class RoundSendOutcome {
    var result: Result<Void, any Error>?
    var failure: (any Error)? {
        if case let .failure(error) = result { return error }
        return nil
    }
    var succeeded: Bool {
        if case .success = result { return true }
        return false
    }
}

/// The headline bulletin and any other `sendWithRound` caller write to iCloud inside the Mac's
/// 30-second sync round: queued while a poller is held, sent by the next `tickRound()`, and never
/// left waiting once rounds end.
@MainActor
final class WiltedMacRoundSendTests: XCTestCase {
    private let flagOn = ["WILTED_LIBRARY_SYNC": "1"]
    private let channelTime = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Rig {
        let model: WiltedMacModel
        let controller: WiltedMacLibrarySyncController
        let hub: WiltedMacBulletinHub
        let transport: BulletinCountingTransport
        let sends: BulletinSendLog
    }

    /// A real model with library sync running against the in-memory server. The poller's first
    /// round has finished and its next one is 30 real seconds away, so `tickRound()` is the test's.
    private func makeRig(_ name: String, account: WiltedMacLibraryAccountFixture? = nil) async throws -> Rig {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory(name),
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { @MainActor in
            model.stopLibrarySync()
            await model.waitForLibrarySyncShutdown()
            await model.close()
        }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let device = model.libraryDeviceID()
        let sends = BulletinSendLog()
        let transport = BulletinCountingTransport(
            inner: InMemoryLibraryTransport(deviceID: device, server: InMemoryLibraryServer(writerDeviceID: device)),
            sends: sends)
        XCTAssertTrue(model.startLibrarySyncIfEnabled(
            environment: flagOn, transport: transport, debounce: .zero, account: account?.source))
        // Kept strongly: stopping clears the model's association.
        let controller = try XCTUnwrap(model.librarySyncController)
        if let account {
            account.signIn(recordName: "round-send-owner")
            await WiltedMacHeadless.eventually("account gate open") { model.libraryAccountStatus == .active }
        }
        try await firstRoundFinished(controller)
        return Rig(model: model, controller: controller, hub: model.bulletinHub, transport: transport, sends: sends)
    }

    private func firstRoundFinished(_ controller: WiltedMacLibrarySyncController) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let poller = controller.inbound?.poller, await poller.cycleCount >= 1 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the poller's first round did not finish")
    }

    private func channel() throws -> LibraryBulletins {
        try LibraryBulletins(alertsEnabled: true, headlinesEnabled: false, updatedAt: channelTime)
    }

    /// Calls the hub's publish step, the one the producer's `publish` closure runs.
    private func publish(_ channel: LibraryBulletins, through hub: WiltedMacBulletinHub) -> RoundSendOutcome {
        waiting { try await hub.publishChannel(channel) }
    }

    /// Runs `call` on its own task and records how it ended, so a call that never returns fails a
    /// wait instead of hanging the test.
    @discardableResult
    private func waiting(_ call: @escaping @MainActor () async throws -> Void) -> RoundSendOutcome {
        let outcome = RoundSendOutcome()
        Task { @MainActor in
            do {
                try await call()
                outcome.result = .success(())
            } catch {
                outcome.result = .failure(error)
            }
        }
        return outcome
    }

    private func isActive(_ model: WiltedMacModel) -> Bool {
        model.preferences.bool(forKey: WiltedMacBulletinHub.activePreferenceKey)
    }

    // MARK: Through the hub

    func testBulletinPublishWaitsForTheRoundThenSendsOnceAndReturns() async throws {
        let rig = try await makeRig("round-send-waits")
        let channel = try channel()
        let outcome = publish(channel, through: rig.hub)
        await WiltedMacHeadless.eventually("the publish waits for the round") { rig.controller.roundSendsWaiting == 1 }
        XCTAssertEqual(rig.sends.count, 0, "nothing reaches the server before the round")
        XCTAssertNil(outcome.result, "the producer's publish has not returned")
        XCTAssertFalse(isActive(rig.model), "the channel is not adopted before it was sent")

        await rig.controller.tickRound()
        await WiltedMacHeadless.eventually("the publish returned") { outcome.result != nil }
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(rig.sends.count, 1, "the round sends it once")
        let stored = try await rig.transport.fetchBulletins()
        XCTAssertEqual(stored, channel)
        XCTAssertTrue(isActive(rig.model), "the channel is adopted after its send")

        await rig.controller.tickRound()
        XCTAssertEqual(rig.sends.count, 1, "a later round does not send it again")
    }

    func testBulletinPublishSendsAtOnceWithoutAPoller() async throws {
        let rig = try await makeRig("round-send-no-poller")
        // No poller: no round is coming.
        await rig.controller.inbound?.stop()?.value
        XCTAssertNil(rig.controller.inbound?.poller)
        let outcome = publish(try channel(), through: rig.hub)
        await WiltedMacHeadless.eventually("the publish returned without a round") { outcome.result != nil }
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(rig.sends.count, 1)
        XCTAssertEqual(rig.controller.roundSendsWaiting, 0)
    }

    func testQueuedBulletinPublishEndsWhenSyncStops() async throws {
        let rig = try await makeRig("round-send-stop")
        let outcome = publish(try channel(), through: rig.hub)
        await WiltedMacHeadless.eventually("the publish waits for the round") { rig.controller.roundSendsWaiting == 1 }

        rig.model.stopLibrarySync()
        await WiltedMacHeadless.eventually("the publish ended with the controller") { outcome.result != nil }
        XCTAssertTrue(outcome.failure is CancellationError, "got \(String(describing: outcome.result))")
        XCTAssertEqual(rig.controller.roundSendsWaiting, 0)
        await rig.model.waitForLibrarySyncShutdown()
        XCTAssertEqual(rig.sends.count, 0, "a stopped controller sends nothing")
        XCTAssertFalse(isActive(rig.model))
    }

    func testQueuedBulletinPublishEndsWithTheAccountErrorWhenTheAccountGateCloses() async throws {
        let account = WiltedMacLibraryAccountFixture()
        let rig = try await makeRig("round-send-account", account: account)
        let outcome = publish(try channel(), through: rig.hub)
        await WiltedMacHeadless.eventually("the publish waits for the round") { rig.controller.roundSendsWaiting == 1 }

        account.emit(.quarantineRequired(.signOut))
        await WiltedMacHeadless.eventually("the publish ended with the poller") { outcome.result != nil }
        XCTAssertNil(rig.controller.inbound?.poller, "sign-out stopped the poller")
        XCTAssertEqual(outcome.failure as? WiltedMacLibraryAccountError, .notApproved,
                       "the producer hears the account hold, which it retries in 30 s")
        XCTAssertEqual(rig.sends.count, 0, "the closed gate refuses the send before any request")
        XCTAssertEqual(rig.controller.roundSendsWaiting, 0)
        XCTAssertFalse(isActive(rig.model))
    }

    func testSendRefusedInsideTheRoundThrowsToTheWaitingPublish() async throws {
        let rig = try await makeRig("round-send-refused")
        rig.sends.refuseSends()
        let outcome = publish(try channel(), through: rig.hub)
        await WiltedMacHeadless.eventually("the publish waits for the round") { rig.controller.roundSendsWaiting == 1 }

        await rig.controller.tickRound()
        await WiltedMacHeadless.eventually("the publish ended") { outcome.result != nil }
        XCTAssertEqual(outcome.failure as? RoundSendTestError, .refused, "the caller gets the send's own error")
        XCTAssertEqual(rig.sends.count, 1)
        XCTAssertFalse(isActive(rig.model), "a refused channel is not adopted")
    }

    // MARK: The queue itself

    func testSeveralQueuedSendsRunInOrderAndEachCallerGetsItsOwnResult() async throws {
        let rig = try await makeRig("round-send-several")
        let order = RoundSendOrder()
        let first = waiting { try await rig.controller.sendWithRound {
            await order.append(1)
            throw RoundSendTestError.refused
        } }
        await WiltedMacHeadless.eventually("first queued") { rig.controller.roundSendsWaiting == 1 }
        let second = waiting { try await rig.controller.sendWithRound { await order.append(2) } }
        await WiltedMacHeadless.eventually("second queued") { rig.controller.roundSendsWaiting == 2 }
        XCTAssertNil(first.result)
        XCTAssertNil(second.result)

        await rig.controller.tickRound()
        await WiltedMacHeadless.eventually("both ended") { first.result != nil && second.result != nil }
        XCTAssertEqual(first.failure as? RoundSendTestError, .refused)
        XCTAssertTrue(second.succeeded, "one send's failure is not another's")
        let ran = await order.values
        XCTAssertEqual(ran, [1, 2], "oldest first, none dropped")
    }

    func testCancelledWaiterEndsAtOnceAndItsSendNeverRuns() async throws {
        let rig = try await makeRig("round-send-cancel")
        let order = RoundSendOrder()
        let outcome = RoundSendOutcome()
        let caller = Task { @MainActor in
            do {
                try await rig.controller.sendWithRound { await order.append(1) }
                outcome.result = .success(())
            } catch {
                outcome.result = .failure(error)
            }
        }
        await WiltedMacHeadless.eventually("queued") { rig.controller.roundSendsWaiting == 1 }

        caller.cancel()
        await WiltedMacHeadless.eventually("the cancelled caller ended without a round") { outcome.result != nil }
        XCTAssertTrue(outcome.failure is CancellationError)
        XCTAssertEqual(rig.controller.roundSendsWaiting, 0)

        await rig.controller.tickRound()
        let ran = await order.values
        XCTAssertEqual(ran, [], "a cancelled caller's send does not run in the next round")
    }
}

private actor RoundSendOrder {
    private(set) var values: [Int] = []
    func append(_ value: Int) { values.append(value) }
}
