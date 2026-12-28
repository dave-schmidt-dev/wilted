import Foundation
import WiltedDomain
import XCTest
@testable import WiltedLibrary

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval
    init(_ start: TimeInterval = 1_000) { time = start }
    var now: Date { lock.withLock { Date(timeIntervalSince1970: time) } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// Holds a request in flight until the test releases it, so ordering needs no wall time.
private actor Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

private final class ChangeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [TransportGateState?] = []
    func record(_ state: TransportGateState?) { lock.withLock { states.append(state) } }
    var all: [TransportGateState?] { lock.withLock { states } }
}

/// The CloudKit adapter's error, as it prints: the shape `TransportPressureClassifier` reads.
private enum FakeCloudKitError: Error {
    case cloudKit(code: Int, message: String)
}

final class TransportPressureClassifierTests: XCTestCase {
    func testRateLimitCarriesTheServersWait() {
        let error = FakeCloudKitError.cloudKit(
            code: 7, message: "Operation throttled by previous server http 429 reply. Retry after 6.8 seconds. (Other operations may be affected)")
        XCTAssertEqual(TransportPressureClassifier.classify(error), TransportPressure(kind: .rateLimited, retryAfter: 6.8))
    }

    func testServiceUnavailableWithoutAWaitIsStillPressure() {
        let error = FakeCloudKitError.cloudKit(code: 6, message: "The operation couldn’t be completed. (CKErrorDomain error 6.)")
        XCTAssertEqual(TransportPressureClassifier.classify(error), TransportPressure(kind: .serviceUnavailable, retryAfter: nil))
    }

    func testAZoneBusyReplyIsRateLimiting() {
        XCTAssertEqual(TransportPressureClassifier.classify(FakeCloudKitError.cloudKit(code: 23, message: "busy"))?.kind, .rateLimited)
    }

    func testACloudKitErrorDomainErrorUsesItsRetryAfterKey() {
        let cases: [(key: String, seconds: Double)] = [
            ("CKErrorRetryAfterKey", 12.5),
            // CloudKit's `CKErrorRetryAfterKey` constant is the string "CKRetryAfter".
            ("CKRetryAfter", 45),
        ]
        for (key, seconds) in cases {
            let error = NSError(domain: "CKErrorDomain", code: 7, userInfo: [key: NSNumber(value: seconds)])
            XCTAssertEqual(TransportPressureClassifier.classify(error),
                           TransportPressure(kind: .rateLimited, retryAfter: seconds), "key \(key)")
        }
    }

    func testOtherErrorsAreNotPressure() {
        XCTAssertNil(TransportPressureClassifier.classify(FakeCloudKitError.cloudKit(code: 3, message: "offline")))
        XCTAssertNil(TransportPressureClassifier.classify(FakeCloudKitError.cloudKit(code: 14, message: "conflict")))
        XCTAssertNil(TransportPressureClassifier.classify(LibraryTransportError.transport("nope")))
        XCTAssertNil(TransportPressureClassifier.classify(TransportThrottled(retryAt: Date())))
    }
}

/// Uses the same concrete actor forwarding shape as the phone's scripted media transport.
private struct ConcreteOwnerForwardingTransport: LibraryTransport {
    let inner: InMemoryLibraryTransport
    var ownerChecks: Counter? = nil
    var notebookCloudWriteMode: NotebookCloudWriteMode = .localOnly
    func verifyOwner() async { ownerChecks?.bump() }
    func verifiedOwnerToken() async -> String? { await inner.verifiedOwnerToken() }
    func operationGeneration() async -> UInt64 { await inner.operationGeneration() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch { try await inner.fetchChanges(since: token) }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await inner.push(changes: changes) }
    func send(intent: LibraryIntent) async throws { try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws { try await inner.publish(record, as: channel) }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await inner.fetchDeviceRecords() }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws { try await inner.commitFetchedState(token) }
    func commitSentState(_ token: LibraryChangeToken?) async throws { try await inner.commitSentState(token) }
}

final class TransportGateTests: XCTestCase {
    func testClosedGateRefusesOwnerProbeBeforeCallingInnerTransport() async throws {
        let clock = TestClock()
        let gate = gate(clock)
        _ = await attempt(gate, calls: Counter(), failing: limited)
        let checks = Counter()
        let inner = InMemoryLibraryTransport(deviceID: "phone", server: InMemoryLibraryServer(writerDeviceID: "mac"))
        let wrapped = ThrottledLibraryTransport(
            wrapping: ConcreteOwnerForwardingTransport(inner: inner, ownerChecks: checks), gate: gate)
        do { try await wrapped.verifyOwner(); XCTFail("closed gate admitted an owner probe") }
        catch { XCTAssertTrue(error is TransportThrottled) }
        XCTAssertEqual(checks.count, 0, "an owner resolver must share the server backoff")
    }

    func testConcreteOwnerForwardingPreservesIdentityAndInvalidationGeneration() async {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let inner = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "configured-owner")
        let forwarding = ConcreteOwnerForwardingTransport(inner: inner, notebookCloudWriteMode: .development)
        let wrapped = ThrottledLibraryTransport(wrapping: forwarding, gate: TransportGate())
        XCTAssertEqual(forwarding.notebookCloudWriteMode, .development)
        XCTAssertEqual(wrapped.notebookCloudWriteMode, .development, "the throttle must preserve the explicit Development capability")
        let paths: [(String, any LibraryTransport)] = [("actor existential", inner), ("forwarding existential", forwarding), ("throttled wrapper", wrapped)]
        let concreteOwner = await inner.verifiedOwnerToken()
        let concreteGeneration = await inner.operationGeneration()
        let forwardedOwner = await forwarding.verifiedOwnerToken()
        let forwardedGeneration = await forwarding.operationGeneration()
        XCTAssertEqual(concreteOwner, "configured-owner", "Concrete actor must read its configured owner")
        XCTAssertEqual(concreteGeneration, 0)
        XCTAssertEqual(forwardedOwner, "configured-owner", "Concrete forwarding must not select the nil protocol default")
        XCTAssertEqual(forwardedGeneration, 0)
        for (name, transport) in paths {
            let owner = await transport.verifiedOwnerToken()
            let generation = await transport.operationGeneration()
            XCTAssertEqual(owner, "configured-owner", name)
            XCTAssertEqual(generation, 0, name)
        }
        await inner.invalidateOperations()
        let invalidatedOwner = await inner.verifiedOwnerToken()
        let invalidatedGeneration = await inner.operationGeneration()
        let invalidatedForwardedOwner = await forwarding.verifiedOwnerToken()
        let invalidatedForwardedGeneration = await forwarding.operationGeneration()
        XCTAssertNil(invalidatedOwner)
        XCTAssertEqual(invalidatedGeneration, 1, "Concrete actor must expose the actual invalidation generation")
        XCTAssertNil(invalidatedForwardedOwner)
        XCTAssertEqual(invalidatedForwardedGeneration, 1, "Forwarding must not select the zero protocol default")
        for (name, transport) in paths {
            let owner = await transport.verifiedOwnerToken()
            let generation = await transport.operationGeneration()
            XCTAssertNil(owner, name)
            XCTAssertEqual(generation, 1, name)
        }
    }

    func testPublicationMethodsForwardReceiptAndBatchProvenance() async throws {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let inner = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "owner")
        let wrapped = ThrottledLibraryTransport(wrapping: inner, gate: TransportGate())
        let value = try LibraryPublication(id: "p", publishedAt: Date(timeIntervalSince1970: 1), writerDeviceID: "mac")
        try await wrapped.publishPublication(value)
        let seen = try await wrapped.readPublication()
        let batch = try await wrapped.fetchChanges(since: nil)
        XCTAssertEqual(seen, value)
        XCTAssertEqual(batch.observedPublication, value)
        XCTAssertEqual(batch.provenance?.ownerToken, "owner")
        let owner = await wrapped.verifiedOwnerToken()
        XCTAssertEqual(owner, "owner")
    }

    func testPressureGateBlocksPublicationReadAndWriteBeforeReachingServer() async throws {
        let clock = TestClock()
        let gate = gate(clock)
        _ = await attempt(gate, calls: Counter(), failing: limited)
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let inner = InMemoryLibraryTransport(deviceID: "mac", server: server)
        let wrapped = ThrottledLibraryTransport(wrapping: inner, gate: gate)
        let value = try LibraryPublication(id: "p", publishedAt: Date(), writerDeviceID: "mac")
        do { try await wrapped.publishPublication(value); XCTFail("closed gate published") }
        catch { XCTAssertTrue(error is TransportThrottled) }
        do { _ = try await wrapped.readPublication(); XCTFail("closed gate read") }
        catch { XCTAssertTrue(error is TransportThrottled) }
        let stored = try await inner.readPublication()
        XCTAssertNil(stored)
    }
    private let limited = FakeCloudKitError.cloudKit(code: 7, message: "throttled. Retry after 1.5 seconds.")

    /// The wake check and the subscription check often send nothing, so after the wait they must
    /// neither reopen a closed gate nor take the probe slot from the next real request.
    func testWakeAndSubscriptionChecksNeverReopenAClosedGate() async throws {
        let clock = TestClock()
        let gate = gate(clock)
        _ = await attempt(gate, calls: Counter(), failing: limited)
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let wrapped = ThrottledLibraryTransport(
            wrapping: InMemoryLibraryTransport(deviceID: "mac", server: server), gate: gate)
        clock.advance(SyncCadence.backoffBase + 0.1)

        try await wrapped.sendPhoneWakeIfDue(now: clock.now)
        let ensured = await wrapped.ensurePhoneWakeSubscription()
        XCTAssertFalse(ensured, "a closed gate leaves the subscription check for a later round")
        let stillClosed = await gate.state
        XCTAssertNotNil(stillClosed, "only a real request reopens the gate")

        let probe = await attempt(gate, calls: Counter())
        XCTAssertNil(probe, "the probe slot is still free for the next real request")
        let reopened = await gate.state
        XCTAssertNil(reopened)
    }

    private func gate(_ clock: TestClock, log: ChangeLog = ChangeLog()) -> TransportGate {
        TransportGate(clock: { clock.now }, jitter: { _ in 0 }, onChange: { log.record($0) })
    }

    private func attempt(
        _ gate: TransportGate,
        priority: TransportPriority = .background,
        calls: Counter,
        failing error: Error? = nil
    ) async -> Error? {
        do {
            try await gate.run(priority: priority) { calls.bump(); if let error { throw error } }
            return nil
        } catch { return error }
    }

    /// The backoff ladder plus a table of `TransportGate.delay` inputs. Each table row names itself in its
    /// failure message, and a failing row does not stop the others.
    func testBackoffGrowsDoublesAndIsCapped() {
        let waits = (1...12).map { TransportGate.delay(failures: $0, retryAfter: nil) }
        XCTAssertEqual(Array(waits.prefix(4)), [5, 10, 20, 40])
        XCTAssertEqual(waits.last, TransportGate.backoffCap)
        XCTAssertEqual(waits, waits.sorted())

        let rows: [(label: String, failures: Int, retryAfter: TimeInterval?, jitter: TimeInterval, expected: TimeInterval)] = [
            ("the server's longer wait wins over the backoff", 1, 30, 0, 30),
            ("a shorter server wait is raised to the backoff base", 1, 1.5, 0, SyncCadence.backoffBase),
            ("2nd failure adds the doubling extra beyond Retry-After", 2, 30, 0, 35),
            ("3rd failure", 3, 30, 0, 40),
            ("4th failure", 4, 30, 0, 50),
            ("jitter is added on top", 2, 30, 2.5, 37.5),
            ("20 failures with no server wait stay at the cap", 20, nil, 0, TransportGate.backoffCap),
        ]
        for row in rows {
            XCTAssertEqual(TransportGate.delay(failures: row.failures, retryAfter: row.retryAfter, jitter: row.jitter),
                           row.expected, row.label)
        }
    }

    func testAPressureReplyClosesTheGateSoLaterCallsSendNothing() async {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        _ = await attempt(gate, calls: calls, failing: limited)
        for _ in 0..<5 {
            let error = await attempt(gate, calls: calls)
            XCTAssertTrue(error is TransportThrottled)
        }
        XCTAssertEqual(calls.count, 1, "closed gate: the five later calls never reached the transport")
    }

    func testAfterTheWaitOneProbeGoesThroughAndSuccessReopens() async {
        let clock = TestClock()
        let log = ChangeLog()
        let gate = gate(clock, log: log)
        let calls = Counter()
        _ = await attempt(gate, calls: calls, failing: limited)
        clock.advance(SyncCadence.backoffBase + 0.1)
        let probe = await attempt(gate, calls: calls)
        XCTAssertNil(probe)
        XCTAssertEqual(calls.count, 2)
        let after = await gate.state
        XCTAssertNil(after)
        XCTAssertEqual(log.all.count, 2)
        XCTAssertNil(log.all.last ?? nil)
    }

    func testFailedProbesBackOffLongerAndAQuietSpellResetsTheCount() async {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        var gaps: [TimeInterval] = []
        for _ in 0..<3 {
            _ = await attempt(gate, calls: calls, failing: limited)
            let state = await gate.state
            gaps.append(state!.retryAt.timeIntervalSince(clock.now))
            clock.advance(gaps.last! + 0.1)
        }
        XCTAssertEqual(gaps, [5, 10, 20])
        let recovered = await attempt(gate, calls: calls)
        XCTAssertNil(recovered)
        clock.advance(TransportGate.quietWindow)
        _ = await attempt(gate, calls: calls, failing: limited)
        let restarted = await gate.state
        XCTAssertEqual(restarted?.consecutiveFailures, 1, "pressure after a quiet spell starts the count over")
        XCTAssertEqual(restarted?.retryAt.timeIntervalSince(clock.now), 5)
    }

    /// A round's first call succeeds and a later one is refused, round after round. The success must not
    /// reset the count, or the gate closes for 5 s every time and the device never stops asking.
    func testPressureSoonAfterASuccessfulProbeKeepsBackingOff() async {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        var gaps: [TimeInterval] = []
        for _ in 0..<4 {
            _ = await attempt(gate, calls: calls, failing: limited)
            let state = await gate.state
            gaps.append(state!.retryAt.timeIntervalSince(clock.now))
            clock.advance(gaps.last! + 0.1)
            let probe = await attempt(gate, calls: calls)
            XCTAssertNil(probe, "the round's first call goes through and reopens the gate")
            clock.advance(0.5)
        }
        XCTAssertEqual(gaps, [5, 10, 20, 40])
    }

    func testTheQuietWindowIsTwoRoundsWhateverTheLastWait() {
        XCTAssertEqual(TransportGate.quietWindow, 2 * SyncCadence.tickInterval)
        XCTAssertLessThan(TransportGate.quietWindow, SyncCadence.backoffCap)
    }

    /// The 2026-10-23 iCloud outage: after the Mac reached the 300 s cap, one call failed every two or
    /// three minutes. Each error must start the count over, not hold the Mac at the cap again.
    func testScatteredOutageErrorsAfterTheCapStartOverInsteadOfHoldingAtTheCap() async {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        let waits = await escalateToTheCap(gate, clock: clock, calls: calls)
        XCTAssertEqual(waits.last, TransportGate.backoffCap)
        clock.advance(150)
        let outage = FakeCloudKitError.cloudKit(code: 6, message: "Service Unavailable. Retry after 19 seconds.")
        _ = await attempt(gate, calls: calls, failing: outage)
        let state = await gate.state
        XCTAssertEqual(state?.consecutiveFailures, 1)
        XCTAssertEqual(state?.retryAt.timeIntervalSince(clock.now), 19, "the server's wait, not the cap")
        clock.advance(19.1)
        let probe = await attempt(gate, calls: calls)
        XCTAssertNil(probe)
        clock.advance(150)
        _ = await attempt(gate, calls: calls, failing: limited)
        let next = await gate.state
        XCTAssertEqual(next?.consecutiveFailures, 1)
        XCTAssertEqual(next?.retryAt.timeIntervalSince(clock.now), SyncCadence.backoffBase)
    }

    func testPressureInsideTheQuietWindowAfterTheCapStaysAtTheCap() async {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        let waits = await escalateToTheCap(gate, clock: clock, calls: calls)
        clock.advance(TransportGate.quietWindow - 0.1)
        _ = await attempt(gate, calls: calls, failing: limited)
        let state = await gate.state
        XCTAssertEqual(state?.consecutiveFailures, waits.count + 1)
        XCTAssertEqual(state?.retryAt.timeIntervalSince(clock.now), TransportGate.backoffCap)
    }

    /// Fails probes until the wait reaches the cap, then lets one probe through and returns the waits.
    private func escalateToTheCap(_ gate: TransportGate, clock: TestClock, calls: Counter) async -> [TimeInterval] {
        var waits: [TimeInterval] = []
        repeat {
            _ = await attempt(gate, calls: calls, failing: limited)
            let state = await gate.state
            waits.append(state!.retryAt.timeIntervalSince(clock.now))
            clock.advance(waits.last! + 0.1)
        } while waits.last! < TransportGate.backoffCap
        let probe = await attempt(gate, calls: calls)
        XCTAssertNil(probe)
        return waits
    }

    func testWhileAProbeIsInFlightOtherCallersStillWait() async {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        _ = await attempt(gate, calls: calls, failing: limited)
        clock.advance(6)
        let gateForProbe = gate
        let entered = Latch(), release = Latch()
        let probe = Task { try await gateForProbe.run { calls.bump(); await entered.open(); await release.wait() } }
        await entered.wait()
        let second = await attempt(gate, calls: calls)
        XCTAssertTrue(second is TransportThrottled)
        await release.open()
        _ = try? await probe.value
        XCTAssertEqual(calls.count, 2)
    }

    func testASuccessFromARequestAdmittedBeforeTheClosureDoesNotReopenTheGate() async throws {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        let entered = Latch(), release = Latch()
        let slow = Task { try await gate.run { calls.bump(); await entered.open(); await release.wait() } }
        await entered.wait()
        _ = await attempt(gate, calls: calls, failing: limited)
        await release.open()
        try await slow.value
        let state = await gate.state
        XCTAssertNotNil(state, "the earlier request's success is stale: the closure stands")
        let next = await attempt(gate, calls: calls)
        XCTAssertTrue(next is TransportThrottled)
    }

    func testAPressureReplyFromAnEarlierRequestDoesNotCompoundTheBackoff() async throws {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        let failure = limited
        let entered = Latch(), release = Latch()
        let slow = Task { try await gate.run { calls.bump(); await entered.open(); await release.wait(); throw failure } }
        await entered.wait()
        _ = await attempt(gate, calls: calls, failing: limited)
        await release.open()
        _ = try? await slow.value
        let state = await gate.state
        XCTAssertEqual(state?.consecutiveFailures, 1)
    }

    func testOtherFailuresDoNotCloseTheGate() async {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        _ = await attempt(gate, calls: calls, failing: FakeCloudKitError.cloudKit(code: 3, message: "offline"))
        let next = await attempt(gate, calls: calls)
        XCTAssertNil(next)
        XCTAssertEqual(calls.count, 2)
    }

    func testTheThrottledTransportGatesServerCallsButNotLocalCommits() async throws {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let clock = TestClock()
        let gate = gate(clock)
        let transport = ThrottledLibraryTransport(wrapping: InMemoryLibraryTransport(deviceID: "mac", server: server), gate: gate)
        _ = try await transport.fetchDeviceRecords()
        _ = await attempt(gate, calls: Counter(), failing: limited)
        do { _ = try await transport.fetchDeviceRecords(); XCTFail("closed gate must throw") } catch { XCTAssertTrue(error is TransportThrottled) }
        try await transport.commitFetchedState(nil)
        try await transport.commitSentState(nil)
    }

    func testPollArrivingFirstDoesNotTakeProbeFromPendingOwnerAction() async {
        let clock = TestClock()
        let gate = gate(clock)
        let calls = Counter()
        _ = await attempt(gate, calls: calls, failing: limited)
        XCTAssertEqual(calls.count, 1)

        let ownerError = await attempt(gate, priority: .ownerAction, calls: calls)
        XCTAssertTrue(ownerError is TransportThrottled)
        XCTAssertEqual(calls.count, 1, "nothing is sent while closed")

        clock.advance(SyncCadence.backoffBase + 0.1)

        let pollError = await attempt(gate, priority: .poll, calls: calls)
        XCTAssertTrue(pollError is TransportThrottled, "poll arriving first does not take probe from pending owner action")
        XCTAssertEqual(calls.count, 1, "poll sent nothing")

        let ownerSuccess = await attempt(gate, priority: .ownerAction, calls: calls)
        XCTAssertNil(ownerSuccess, "owner action took the probe and succeeded")
        XCTAssertEqual(calls.count, 2)

        let pollSuccess = await attempt(gate, priority: .poll, calls: calls)
        XCTAssertNil(pollSuccess, "gate reopened after successful probe")
        XCTAssertEqual(calls.count, 3)
    }

    func testDefaultJitterStaysWithinAQuarterOfTheExtraWait() async throws {
        let clock = TestClock()
        let gate = TransportGate(clock: { clock.now })
        let calls = Counter()
        for failures in 1...6 {
            _ = await attempt(gate, calls: calls, failing: limited)
            let current = await gate.state
            let state = try XCTUnwrap(current)
            let wait = state.retryAt.timeIntervalSince(clock.now)
            let floor = TransportGate.delay(failures: failures, retryAfter: 1.5)
            let extra = TransportGate.extraWait(failures: failures)
            XCTAssertGreaterThanOrEqual(wait, floor - 0.001)
            XCTAssertLessThanOrEqual(wait, min(TransportGate.backoffCap, floor + extra / 4) + 0.001)
            clock.advance(wait)
        }
    }
}

final class TransportGateStatusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000)

    func testTheLineSaysWhatIsHappeningAndWhen() {
        let rows: [(label: String, wait: TimeInterval, failures: Int, line: String)] = [
            ("44.2 s rounds up to 45", 44.2, 2, "iCloud is rate limiting sync. Retrying in 45 s."),
            ("the last fraction of a second rounds up to 1", 0.2, 1, "iCloud is rate limiting sync. Retrying in 1 s."),
        ]
        for row in rows {
            let state = TransportGateState(kind: .rateLimited, retryAt: now.addingTimeInterval(row.wait),
                                           consecutiveFailures: row.failures)
            XCTAssertEqual(state.notice(now: now), row.line, row.label)
        }
    }

    func testLongWaitsAreInMinutes() {
        let state = TransportGateState(kind: .serviceUnavailable, retryAt: now.addingTimeInterval(200), consecutiveFailures: 6)
        XCTAssertEqual(state.notice(now: now), "iCloud is temporarily unavailable. Retrying in 4 min.")
    }

    func testThePastRetryTimeReadsRetryingNowNotANegativeCountdown() {
        let state = TransportGateState(kind: .rateLimited, retryAt: now.addingTimeInterval(-3), consecutiveFailures: 1)
        XCTAssertEqual(state.notice(now: now), "iCloud is rate limiting sync. Retrying now.")
    }

    func testTheResumeTimeVariantNamesTheClockTimeOnlyWhileItIsInTheFuture() {
        let state = TransportGateState(kind: .rateLimited, retryAt: now.addingTimeInterval(30), consecutiveFailures: 1)
        let waiting = state.noticeWithResumeTime(now: now, retrying: false)
        XCTAssertTrue(waiting.hasPrefix("iCloud is rate limiting sync. Retrying at "), waiting)
        XCTAssertTrue(waiting.hasSuffix("."), waiting)
    }

    func testARetryInFlightOrDueNeverShowsATimeThatHasPassed() {
        let state = TransportGateState(kind: .serviceUnavailable, retryAt: now.addingTimeInterval(-40), consecutiveFailures: 1)
        let due = "iCloud is temporarily unavailable. Retrying now…"
        XCTAssertEqual(state.noticeWithResumeTime(now: now, retrying: false), due, "the time has passed: no past time")
        let future = TransportGateState(kind: .serviceUnavailable, retryAt: now.addingTimeInterval(30), consecutiveFailures: 1)
        XCTAssertEqual(future.noticeWithResumeTime(now: now, retrying: true), due, "in flight beats a future time")
    }

    func testALaterScheduledAttemptReplacesTheGatesOwnTime() {
        let state = TransportGateState(kind: .rateLimited, retryAt: now.addingTimeInterval(-5), consecutiveFailures: 1)
        let later = now.addingTimeInterval(10)
        let line = state.noticeWithResumeTime(now: now, retrying: false, attemptAt: later)
        XCTAssertTrue(line.contains("Retrying at "), line)
        XCTAssertTrue(line.contains(later.formatted(date: .omitted, time: .standard)), line)
    }
}
