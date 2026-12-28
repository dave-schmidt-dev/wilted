import Foundation
import WiltedDomain
@testable import WiltedLibrary
@testable import WiltedProducer
import XCTest
@testable import WiltedMac

/// Counts each server call the Mac makes, by the method that makes it.
private final class CallCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var times: [String: [Date]] = [:]
    func bump(_ name: String, at date: Date = Date()) { lock.withLock { counts[name, default: 0] += 1; times[name, default: []].append(date) } }
    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
    var total: Int { lock.withLock { counts.values.reduce(0, +) } }
    func calls(_ name: String) -> [Date] { lock.withLock { times[name] ?? [] } }
}

private struct CountingTransport: LibraryTransport {
    let inner: InMemoryLibraryTransport
    let counts: CallCounts
    let now: @Sendable () -> Date
    /// Throws this once, from the next `poll`.
    let failure: FailureOnce?
    /// Controls the wake send in controller tests; nil forwards straight through.
    var wakeScript: WakeScript? = nil
    /// Watches the server's wake record so tests count actual wake saves, not checks.
    var wakeServer: InMemoryLibraryServer? = nil

    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        counts.bump("fetchChanges", at: now()); return try await inner.fetchChanges(since: token)
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult {
        counts.bump("push", at: now()); return try await inner.push(changes: changes)
    }
    func send(intent: LibraryIntent) async throws { counts.bump("send", at: now()); try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { counts.bump("listIntents", at: now()); return try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        counts.bump("publish", at: now()); try await inner.publish(record, as: channel)
    }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords {
        counts.bump("fetchDeviceRecords", at: now()); return try await inner.fetchDeviceRecords()
    }
    func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult {
        counts.bump("poll", at: now())
        try failure?.throwIfArmed()
        return try await inner.poll(options)
    }
    func sendPhoneWakeIfDue(now: Date) async throws {
        counts.bump("sendPhoneWakeIfDue", at: now)
        let before: Date?
        if let wakeServer { before = await wakeServer.currentPhoneWakeAt() } else { before = nil }
        if let wakeScript {
            try await wakeScript.run { try await inner.sendPhoneWakeIfDue(now: now) }
        } else {
            try await inner.sendPhoneWakeIfDue(now: now)
        }
        if let wakeServer {
            let after = await wakeServer.currentPhoneWakeAt()
            if after != before { counts.bump("phoneWakeSave", at: now) }
        }
    }
}

private struct WakeTestError: Error, CustomStringConvertible, Equatable {
    let name: String
    var description: String { name }
}

/// Controls the test transport's `sendPhoneWakeIfDue`: pass through, throw a chosen error, or hang
/// until released or cancelled.
private final class WakeScript: @unchecked Sendable {
    private let lock = NSLock()
    private var hangs = false
    private var failure: (any Error)?
    private var enteredCount = 0
    private var cancelledCount = 0
    private var released = false
    private var cancelRequested = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var hangWaiters: [CheckedContinuation<Void, any Error>] = []

    var entered: Int { lock.withLock { enteredCount } }
    var cancelled: Bool { lock.withLock { cancelledCount > 0 } }

    func hang() { lock.withLock { hangs = true; failure = nil; released = false; cancelRequested = false } }
    func fail(with error: any Error) { lock.withLock { failure = error; hangs = false } }
    func release() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            released = true
            let current = hangWaiters
            hangWaiters = []
            return current
        }
        for waiter in waiters { waiter.resume() }
    }

    func run(forward: @escaping @Sendable () async throws -> Void) async throws {
        let start: (hangs: Bool, failure: (any Error)?, waiters: [CheckedContinuation<Void, Never>]) = lock.withLock {
            enteredCount += 1
            let waiters = enteredWaiters
            enteredWaiters = []
            return (hangs, failure, waiters)
        }
        for waiter in start.waiters { waiter.resume() }
        if let failure = start.failure { throw failure }
        guard start.hangs else {
            try await forward()
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = lock.withLock {
                    if cancelRequested { return .failure(CancellationError()) }
                    if released { return .success(()) }
                    hangWaiters.append(continuation)
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            let waiters = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
                cancelRequested = true
                cancelledCount += 1
                let current = hangWaiters
                hangWaiters = []
                return current
            }
            for waiter in waiters { waiter.resume(throwing: CancellationError()) }
        }
    }
}

private final class SendOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<Void, any Error>?
    func set(_ result: Result<Void, any Error>) { lock.withLock { value = result } }
    var result: Result<Void, any Error>? { lock.withLock { value } }
}

private final class FailureOnce: @unchecked Sendable {
    struct Limited: Error, CustomStringConvertible {
        var description: String { "cloudKit(code: 7, message: \"Retry after 120 seconds\")" }
    }
    private let lock = NSLock()
    private var armed = false
    func arm() { lock.withLock { armed = true } }
    func throwIfArmed() throws {
        let fire = lock.withLock { () -> Bool in defer { armed = false }; return armed }
        if fire { throw Limited() }
    }
}

private actor NullSink: LibraryIntentSink {
    func receive(_ intent: LibraryIntent) async throws {}
}

/// The Mac's cadence rule: one sync round per 30 s, one batched read in it, and a rate limit that
/// holds the whole tick. Time is virtual; the server is the in-memory reference.
@MainActor
final class WiltedMacSyncRoundTests: XCTestCase {
    private struct Rig {
        let time = VirtualTime()
        let counts = CallCounts()
        let server = InMemoryLibraryServer(writerDeviceID: "mac-test")
        let failure = FailureOnce()
        var gate: TransportGate!
        var transport: ThrottledLibraryTransport!
        var poller: WiltedMacInboundPoller!
        var rounds: Counter!
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private func makeRig() -> Rig {
        var rig = Rig()
        let time = rig.time
        rig.gate = TransportGate(clock: { time.now })
        let inner = InMemoryLibraryTransport(deviceID: "mac-test", server: rig.server)
        let counting = CountingTransport(inner: inner, counts: rig.counts, now: { time.now }, failure: rig.failure)
        rig.transport = ThrottledLibraryTransport(wrapping: counting, gate: rig.gate)
        rig.rounds = Counter()
        let rounds = rig.rounds!
        rig.poller = WiltedMacInboundPoller(
            transport: rig.transport, sink: NullSink(), deviceID: "mac-test", gate: rig.gate,
            publishRound: { rounds.bump() },
            clock: { time.now }, sleep: { try await time.sleep($0.timeInterval) })
        return rig
    }

    func testAnIdleRoundIsOneBatchedReadAndNothingElse() async throws {
        let rig = makeRig()
        await rig.poller.pollNow()
        XCTAssertEqual(rig.counts.count("poll"), 1)
        XCTAssertEqual(rig.counts.total, 1, "intents and playback records share the one read")
        XCTAssertEqual(rig.rounds.count, 1, "the Mac's own writes run inside the round")
    }

    func testTenIdleMinutesAreAtMostOneRoundPerThirtySeconds() async throws {
        let rig = makeRig()
        await rig.poller.start()
        await waitForRound(rig, count: 1)
        await waitForTimerSleep(rig.time)
        for expectedRound in 2...21 {
            await rig.time.advance(by: 30)
            await waitForRound(rig, count: expectedRound)
            if expectedRound < 21 { await waitForTimerSleep(rig.time) }
        }
        let polls = rig.counts.calls("poll")
        XCTAssertEqual(polls.count, 21, "one at start, then every 30 s")
        let gaps = zip(polls.dropFirst(), polls).map { $0.timeIntervalSince($1) }
        XCTAssertTrue(gaps.allSatisfy { $0 >= 29.999 }, "no round starts sooner than 30 s after the last: \(gaps)")
        XCTAssertEqual(rig.counts.total, polls.count, "nothing but the round talks to the server")
        XCTAssertLessThanOrEqual(Double(rig.counts.total) / 10, 2.1, "idle ops per minute")
        await rig.poller.stop()
    }

    private func waitForRound(_ rig: Rig, count: Int) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if (await rig.poller.cycleCount) >= count { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Timed out waiting for sync round \(count)")
    }

    private func waitForTimerSleep(_ time: VirtualTime) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if time.pendingSleeperCount > 0 { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Timed out waiting for the next 30-second timer sleep")
    }

    func testARateLimitHoldsTheWholeTickForTheRetryAfter() async throws {
        let rig = makeRig()
        await rig.poller.start()
        await rig.time.advance(by: 31)
        XCTAssertEqual(rig.counts.count("poll"), 2)
        rig.failure.arm()
        await rig.time.advance(by: 30)
        XCTAssertEqual(rig.counts.count("poll"), 3, "this round met the limit")
        let before = rig.counts.total
        await rig.time.advance(by: 100)
        XCTAssertEqual(rig.counts.total, before, "the server asked for 120 s, so nothing is sent for 120 s")
        await rig.time.advance(by: 25)
        XCTAssertEqual(rig.counts.count("poll"), 4, "the first round after the wait is the probe")
        await rig.poller.stop()
    }

    func testAPullDuringARoundJoinsItAndAPullWhileLimitedSendsNothing() async throws {
        let rig = makeRig()
        await rig.poller.start()
        await rig.time.advance(by: 5)
        async let first = rig.poller.refreshNow()
        async let second = rig.poller.refreshNow()
        _ = await (first, second)
        XCTAssertLessThanOrEqual(rig.counts.count("poll"), 2, "two pulls cost at most one extra round")

        rig.failure.arm()
        await rig.time.advance(by: 30)
        let before = rig.counts.total
        let outcome = await rig.poller.refreshNow()
        if case .throttled? = outcome {} else { XCTFail("a pull while the gate is closed shows the retry state, got \(String(describing: outcome))") }
        XCTAssertEqual(rig.counts.total, before)
        await rig.poller.stop()
    }

    func testThePlayingCheckpointAndStatisticsDoNotRunTheirOwnTimers() throws {
        let controller = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WiltedMac/ViewModel/WiltedMacModel+LibrarySync.swift"), encoding: .utf8)
        XCTAssertTrue(controller.contains("relaysIntents: false"), "the publisher does not read intents a second time")
        XCTAssertFalse(controller.contains("_ = lifetimeStatistics"), "the listening clock does not wake the publisher")
        XCTAssertTrue(controller.contains("publishRound:"), "the Mac's writes ride the sync round")
    }

    func testRescanIsRareOnceAPeerIsKnown() {
        XCTAssertEqual(WiltedMacInboundPoller.rediscoverEveryCycles, 4)
        XCTAssertEqual(WiltedMacInboundPoller.rediscoverEveryCyclesWithPeers, 40)
    }

    // MARK: - Phone wake

    private let wakeFeedURL = URL(string: "https://feeds.example.test/wake.xml")!
    private let wakeCreated = Timestamp(Date(timeIntervalSince1970: 1_800_000_000))

    private func bootstrappedModel(_ name: String) async throws -> (WiltedMacModel, LocalLibraryStore) {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory(name),
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            preferences: WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return (model, try XCTUnwrap(model.store))
    }

    private func seedWakeEpisodes(_ store: LocalLibraryStore, count: Int) async throws -> [ItemID] {
        let feedID = try ItemID.derivePodcastFeed(from: wakeFeedURL)
        try await store.save(feed: try PodcastFeed(
            itemID: feedID, canonicalURL: wakeFeedURL, title: "Wake show", createdAt: wakeCreated))
        var ids: [ItemID] = []
        for index in 0..<count {
            let guid = "wake-\(index)"
            let enclosure = URL(string: "https://media.example.test/\(guid).mp3")!
            let id = try ItemID.derivePodcastEpisode(feedURL: wakeFeedURL, rssGUID: guid, enclosureURL: enclosure)
            try await store.save(episode: try PodcastEpisode(
                itemID: id, feedID: feedID, feedURL: wakeFeedURL, rssGUID: guid, title: "Episode \(index)",
                publishedTime: Timestamp(Date(timeIntervalSince1970: 1_800_000_000 + Double(index))),
                enclosureURL: enclosure, enclosureMediaType: "audio/mpeg", createdAt: wakeCreated))
            ids.append(id)
        }
        return ids
    }

    private func makeWakeRig(
        _ name: String, model: WiltedMacModel, store: LocalLibraryStore,
        wakeScript: WakeScript? = nil, tickRoundFromPoller: Bool = false
    ) async throws -> WakeRig {
        let time = VirtualTime(start: Date(timeIntervalSince1970: 1_800_000_000))
        let counts = CallCounts()
        let failure = FailureOnce()
        let server = InMemoryLibraryServer(writerDeviceID: "mac-test")
        let inner = InMemoryLibraryTransport(deviceID: "mac-test", server: server)
        let counting = CountingTransport(
            inner: inner, counts: counts, now: { time.now }, failure: failure,
            wakeScript: wakeScript, wakeServer: server)
        let gate = TransportGate(clock: { time.now })
        let gated = WiltedMacAccountGatedLibraryTransport(
            inner: counting, gate: WiltedMacLibraryAccountGate(open: true))
        let transport = ThrottledLibraryTransport(wrapping: gated, gate: gate)
        let sink = WiltedMacLibraryIntentSink()
        let source = WiltedMacLocalLibraryStateSource(
            store: store, deviceID: "mac-test", playback: { nil }, reusesUnchangedState: true)
        let publisher = WiltedMacLibraryPublisher(
            source: source, transport: transport, sink: sink, isEnabled: true,
            relaysIntents: false, clock: { time.now })
        let controller = WiltedMacLibrarySyncController(
            model: model, publisher: publisher, sink: sink, debounce: .zero, minimumInterval: .zero)
        let inbound = WiltedMacInboundRuntime(
            source: WiltedMacLibraryReadyAudioSource(store: store), transport: transport,
            directory: wiltedTemporaryDirectory("\(name)-inbound"), deviceID: "mac-test",
            onDeviceRecords: { _ in })
        controller.inbound = inbound
        if tickRoundFromPoller {
            _ = inbound.start(sink: sink, publishRound: { [weak controller] in await controller?.tickRound() })
        } else {
            _ = inbound.start(sink: sink, publishRound: {})
        }
        let poller = try XCTUnwrap(inbound.poller)
        await waitForPollerCycle(poller)
        let rig = WakeRig(
            model: model, store: store, time: time, counts: counts, server: server,
            transport: transport, publisher: publisher, controller: controller,
            poller: poller, failure: failure, wakeScript: wakeScript)
        addTeardownBlock { @MainActor in
            wakeScript?.release()
            rig.controller.stop()
            await rig.controller.waitForPhoneWake()
            await rig.controller.close()
            await rig.model.close()
        }
        return rig
    }

    private func waitForPollerCycle(_ poller: WiltedMacInboundPoller, count: Int = 1) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if (await poller.cycleCount) >= count { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Timed out waiting for poller cycle \(count)")
    }

    func testAnIdleRoundWithNoWakePendingIsOneBatchedReadAndNoWrite() async throws {
        let (model, store) = try await bootstrappedModel("wake-idle-round")
        _ = try await seedWakeEpisodes(store, count: 1)
        let rig = try await makeWakeRig(
            "wake-idle-round", model: model, store: store, tickRoundFromPoller: true)
        await rig.controller.waitForPhoneWake()
        let launchWake = await rig.server.currentPhoneWakeAt()
        XCTAssertNotNil(launchWake, "the launch round sent its one wake")

        let polls = rig.counts.count("poll")
        let pushes = rig.counts.count("push")
        let publishes = rig.counts.count("publish")
        let fetches = rig.counts.count("fetchChanges")
        let wakeSaves = rig.counts.count("phoneWakeSave")
        let wakeChecks = rig.counts.count("sendPhoneWakeIfDue")
        let passes = rig.controller.passCount

        await rig.poller.pollNow()
        await rig.controller.waitForPhoneWake()

        XCTAssertEqual(rig.controller.passCount, passes + 1, "the round ran its publisher pass")
        XCTAssertEqual(rig.counts.count("poll") - polls, 1, "one batched read")
        XCTAssertEqual(rig.counts.count("push") - pushes, 0, "no library state written")
        XCTAssertEqual(rig.counts.count("publish") - publishes, 0, "no playback record written")
        XCTAssertEqual(rig.counts.count("fetchChanges") - fetches, 0, "the baseline read is cached")
        XCTAssertEqual(rig.counts.count("phoneWakeSave") - wakeSaves, 0, "no wake record saved with no wake pending")
        XCTAssertEqual(rig.counts.count("sendPhoneWakeIfDue") - wakeChecks, 1, "the round checks the pacer locally")
    }

    func testOneHundredTwentyRoundsWithALibraryChangeSendAtMostThreeWakes() async throws {
        let (model, store) = try await bootstrappedModel("wake-120-rounds")
        let ids = try await seedWakeEpisodes(store, count: 120)
        let rig = try await makeWakeRig("wake-120-rounds", model: model, store: store)
        for round in 0..<120 {
            _ = try await store.retireEpisode(ids[round])
            await rig.controller.tickRound()
            await rig.controller.waitForPhoneWake()
            if round < 119 { await rig.time.advance(by: 30) }
        }
        XCTAssertEqual(rig.counts.count("push"), 120, "every round had a library change to send")
        XCTAssertEqual(rig.counts.count("sendPhoneWakeIfDue"), 120, "the round checked the pacer each time")
        let saves = rig.counts.count("phoneWakeSave")
        XCTAssertGreaterThanOrEqual(saves, 2)
        XCTAssertLessThanOrEqual(saves, SyncCadence.phoneWakesPerHour, "at most three wakes in an hour")
    }

    func testAHangingWakeLeavesTheNextTenRoundsOnTimeAndStartsNoSecondWake() async throws {
        let (model, store) = try await bootstrappedModel("wake-hangs")
        let script = WakeScript()
        script.hang()
        let rig = try await makeWakeRig("wake-hangs", model: model, store: store, wakeScript: script)
        await rig.controller.tickRound()
        await WiltedMacHeadless.eventually("the wake send hangs") { script.entered == 1 }
        XCTAssertEqual(rig.counts.count("sendPhoneWakeIfDue"), 1)

        let ran = Counter()
        let rounds = Task { @MainActor in
            for _ in 0..<10 {
                await rig.controller.tickRound()
                ran.bump()
            }
        }
        await WiltedMacHeadless.eventually("ten more rounds finish while the wake hangs") { ran.count == 10 }
        XCTAssertEqual(rig.controller.passCount, 11, "every round ran its publisher pass")
        XCTAssertEqual(rig.counts.count("sendPhoneWakeIfDue"), 1, "no second wake started while one runs")
        XCTAssertEqual(script.entered, 1)
        XCTAssertNil(rig.controller.lastFailure)
        script.release()
        await rounds.value
        await rig.controller.waitForPhoneWake()
    }

    func testAWakeFailureIsLoggedOncePerDistinctErrorAndLeavesTheRoundSendsResolved() async throws {
        let (model, store) = try await bootstrappedModel("wake-fails")
        let script = WakeScript()
        script.fail(with: WakeTestError(name: "first"))
        let rig = try await makeWakeRig("wake-fails", model: model, store: store, wakeScript: script)
        let ran = Counter()
        let outcome = SendOutcome()
        let waiter = Task { @MainActor in
            do {
                try await rig.controller.sendWithRound { ran.bump() }
                outcome.set(.success(()))
            } catch {
                outcome.set(.failure(error))
            }
        }
        await WiltedMacHeadless.eventually("the send waits for the round") {
            rig.controller.roundSendsWaiting == 1
        }
        await rig.controller.tickRound()
        await WiltedMacHeadless.eventually("the queued send resolved") { outcome.result != nil }
        await rig.controller.waitForPhoneWake()
        await waiter.value
        if let result = outcome.result, case .success = result {
        } else {
            XCTFail("the round's other send failed: \(String(describing: outcome.result))")
        }
        XCTAssertEqual(ran.count, 1)
        XCTAssertEqual(script.entered, 1)
        XCTAssertEqual(rig.controller.phoneWakeFailureLogCount, 1)
        XCTAssertNil(rig.controller.lastFailure, "a wake failure never fails the round")

        await rig.controller.tickRound()
        await rig.controller.waitForPhoneWake()
        XCTAssertEqual(rig.controller.phoneWakeFailureLogCount, 1, "the same error is logged once")

        script.fail(with: WakeTestError(name: "second"))
        await rig.controller.tickRound()
        await rig.controller.waitForPhoneWake()
        XCTAssertEqual(rig.controller.phoneWakeFailureLogCount, 2, "a distinct error is logged once")
    }

    func testAClosedThrottleGateSendsNoWake() async throws {
        let (model, store) = try await bootstrappedModel("wake-closed-gate")
        let rig = try await makeWakeRig("wake-closed-gate", model: model, store: store)
        rig.failure.arm()
        _ = try? await rig.transport.poll([.intents])
        await rig.controller.tickRound()
        await rig.controller.waitForPhoneWake()
        XCTAssertEqual(rig.counts.count("sendPhoneWakeIfDue"), 0, "the closed gate refuses the wake before the transport")
        XCTAssertEqual(rig.counts.count("fetchChanges"), 0, "the publisher's read is refused too")
        let wake = await rig.server.currentPhoneWakeAt()
        XCTAssertNil(wake)
        XCTAssertEqual(rig.controller.phoneWakeFailureLogCount, 0, "a closed gate reports itself and is not logged as a wake failure")
    }

    func testStoppingTheControllerCancelsAHangingWakeTask() async throws {
        let (model, store) = try await bootstrappedModel("wake-stop")
        let script = WakeScript()
        script.hang()
        let rig = try await makeWakeRig("wake-stop", model: model, store: store, wakeScript: script)
        await rig.controller.tickRound()
        await WiltedMacHeadless.eventually("the wake send hangs") { script.entered == 1 }
        rig.controller.stop()
        await WiltedMacHeadless.eventually("the hanging wake saw cancellation") { script.cancelled }
        await rig.controller.waitForPhoneWake()
        XCTAssertTrue(script.cancelled)
    }
}

private struct WakeRig {
    let model: WiltedMacModel
    let store: LocalLibraryStore
    let time: VirtualTime
    let counts: CallCounts
    let server: InMemoryLibraryServer
    let transport: ThrottledLibraryTransport
    let publisher: WiltedMacLibraryPublisher
    let controller: WiltedMacLibrarySyncController
    let poller: WiltedMacInboundPoller
    let failure: FailureOnce
    let wakeScript: WakeScript?
}

private extension Duration {
    var timeInterval: TimeInterval { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
