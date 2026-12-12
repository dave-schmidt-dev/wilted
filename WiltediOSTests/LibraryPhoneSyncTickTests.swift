import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// Counts each server call the phone makes, by the method that makes it.
private final class PhoneCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func bump(_ name: String) { lock.withLock { counts[name, default: 0] += 1 } }
    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
    var total: Int { lock.withLock { counts.values.reduce(0, +) } }
}

/// Parks one real transport round until the test has started its joining pull.
private actor PhoneRoundBarrier {
    private var entered: XCTestExpectation?
    private var release: CheckedContinuation<Void, Never>?

    func arm(_ expectation: XCTestExpectation) { entered = expectation }

    func parkIfArmed() async {
        guard let entered else { return }
        self.entered = nil
        await withCheckedContinuation { continuation in
            release = continuation
            entered.fulfill()
        }
    }

    func finish() {
        entered = nil
        release?.resume()
        release = nil
    }
}

/// Acknowledges actual timer registration. Clock movement waits for the round to
/// complete and install its next nap instead of assuming a finite settle is enough.
private final class PhoneTimerBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var deadline: Date?
    private var exactExpected: [(Date, XCTestExpectation)] = []
    private var strictlyAfterExpected: [(Date, XCTestExpectation)] = []

    func installed(deadline: Date) {
        let ready = lock.withLock { () -> [XCTestExpectation] in
            self.deadline = deadline
            let ready = exactExpected.filter { $0.0 == deadline }.map { $0.1 }
                + strictlyAfterExpected.filter { deadline > $0.0 }.map { $0.1 }
            exactExpected.removeAll { $0.0 == deadline }
            strictlyAfterExpected.removeAll { deadline > $0.0 }
            return ready
        }
        ready.forEach { $0.fulfill() }
    }

    func registration(at deadline: Date) -> XCTestExpectation {
        let event = XCTestExpectation(description: "tick installed nap until \(deadline)")
        let ready = lock.withLock { () -> Bool in
            if self.deadline == deadline { return true }
            exactExpected.append((deadline, event))
            return false
        }
        if ready { event.fulfill() }
        return event
    }

    /// The next timer belongs to a round that has not completed yet. Its deadline must be after
    /// the nap that woke the round, but depends on the actual completion time.
    func registration(after deadline: Date) -> XCTestExpectation {
        let event = XCTestExpectation(description: "tick installed nap after \(deadline)")
        let ready = lock.withLock { () -> Bool in
            if let current = self.deadline, current > deadline { return true }
            strictlyAfterExpected.append((deadline, event))
            return false
        }
        if ready { event.fulfill() }
        return event
    }
}

private struct CountingPhoneTransport: LibraryTransport {
    let inner: InMemoryLibraryTransport
    let calls: PhoneCalls
    /// Throws a Retry-After rate limit from the next `poll` while armed.
    let limit: PhoneLimit
    let roundBarrier: PhoneRoundBarrier
    /// Calls that make no request (kept out of `calls`, which counts server traffic).
    var local = PhoneCalls()

    func expireOwnerLookup() async { local.bump("expireOwnerLookup"); await inner.expireOwnerLookup() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        calls.bump("fetchChanges"); return try await inner.fetchChanges(since: token)
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult {
        calls.bump("push"); return try await inner.push(changes: changes)
    }
    func send(intent: LibraryIntent) async throws { calls.bump("send"); try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { calls.bump("listIntents"); return try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        calls.bump("publish"); try await inner.publish(record, as: channel)
    }
    func publish(_ records: [(record: DevicePlaybackPosition, channel: PlaybackChannel)]) async throws {
        calls.bump("publish"); try await inner.publish(records)
    }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords {
        calls.bump("fetchDeviceRecords"); return try await inner.fetchDeviceRecords()
    }
    func mediaOffers() async throws -> [LibraryMediaOffer] { calls.bump("mediaOffers"); return try await inner.mediaOffers() }
    func intentOutcomes() async throws -> [IntentOutcome] { calls.bump("intentOutcomes"); return try await inner.intentOutcomes() }
    func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult {
        calls.bump("poll")
        await roundBarrier.parkIfArmed()
        try limit.throwIfArmed()
        return try await inner.poll(options)
    }
}

private final class PhoneLimit: @unchecked Sendable {
    struct Limited: Error, CustomStringConvertible {
        var description: String { "cloudKit(code: 7, message: \"Retry after 120 seconds\")" }
    }
    private let lock = NSLock()
    private var pollsBeforeFailure: Int?
    func arm(afterSuccessfulPolls count: Int = 0) { lock.withLock { pollsBeforeFailure = count } }
    func throwIfArmed() throws {
        let fire = lock.withLock { () -> Bool in
            guard let remaining = pollsBeforeFailure else { return false }
            if remaining == 0 {
                pollsBeforeFailure = nil
                return true
            }
            pollsBeforeFailure = remaining - 1
            return false
        }
        if fire { throw Limited() }
    }
}

/// The phone's cadence rule: one tick runs every 30 seconds when active or playing, hourly at idle,
/// and every five minutes for a paused connected car. Each round batches reads, decisions send once
/// and wait for the round, rate limits hold the whole tick, and pulls coalesce. Time is virtual.
@MainActor
final class LibraryPhoneSyncTickTests: XCTestCase {
    private struct Rig {
        let model: LibraryAppModel
        let time: VirtualTime
        let calls: PhoneCalls
        let limit: PhoneLimit
        let server: InMemoryLibraryServer
        let roundBarrier: PhoneRoundBarrier
        let timerBarrier: PhoneTimerBarrier
        let local: PhoneCalls
    }

    private let entry = try! ItemID(rawValue: "item-a")

    private func makeRig(recovery: LibraryAccountRecovery? = nil) async throws -> Rig {
        let time = VirtualTime()
        let calls = PhoneCalls()
        let limit = PhoneLimit()
        let roundBarrier = PhoneRoundBarrier()
        let timerBarrier = PhoneTimerBarrier()
        let local = PhoneCalls()
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let transport = CountingPhoneTransport(
            inner: InMemoryLibraryTransport(deviceID: "phone", server: server), calls: calls, limit: limit,
            roundBarrier: roundBarrier, local: local)
        UserDefaults(suiteName: "library-phone-tick-tests")!.removePersistentDomain(forName: "library-phone-tick-tests")
        let model = LibraryAppModel(
            transport: transport, deviceID: "phone", recovery: recovery,
            handoffTiming: LibraryHandoffTiming(
                observeInterval: SyncCadence.tickInterval, sleep: { seconds in
                    try await time.sleep(seconds, registered: { deadline in
                        timerBarrier.installed(deadline: deadline)
                    })
                }, settleSleep: { _ in }),
            preferences: UserDefaults(suiteName: "library-phone-tick-tests")!,
            now: { time.now }, timeZone: TimeZone(identifier: "UTC")!,
            throttleSleep: { try await time.sleep($0) })
        await model.sceneBecameActive()
        await model.start()
        return Rig(model: model, time: time, calls: calls, limit: limit, server: server,
                   roundBarrier: roundBarrier, timerBarrier: timerBarrier, local: local)
    }

    func testAnIdlePhoneInFrontMakesAtMostAboutTwoAndAThirdRequestsAMinute() async throws {
        let rig = try await makeRig()
        let before = rig.calls.total
        // Move one interval at a time, each only after the last round has finished and installed
        // its nap: one ten-minute jump lets a loaded machine wake a nap before its round re-arms.
        for _ in 0..<20 {
            await waitFor(rig.timerBarrier.registration(at: rig.time.now.addingTimeInterval(30)))
            await rig.time.advance(by: 30)
        }
        await waitFor(rig.timerBarrier.registration(at: rig.time.now.addingTimeInterval(30)))
        let spent = rig.calls.total - before
        XCTAssertEqual(rig.calls.count("poll") - 1, 20, "one batched read per 30 s round")
        XCTAssertEqual(rig.calls.count("fetchDeviceRecords") + rig.calls.count("mediaOffers") + rig.calls.count("intentOutcomes"), 0,
                       "records, offers and outcomes ride the one read")
        XCTAssertLessThanOrEqual(Double(spent) / 10, 2.35, "idle requests per minute: \(spent) in 10 minutes")
    }

    /// A suspended phone may have missed iCloud's account-change notice, so activation makes the
    /// next round ask which account is signed in before it writes anything.
    func testComingToTheFrontExpiresTheReusedAccountLookup() async throws {
        let rig = try await makeRig()
        let before = rig.local.count("expireOwnerLookup")
        await rig.model.sceneBecameBackground()
        await rig.model.sceneBecameActive()
        XCTAssertEqual(rig.local.count("expireOwnerLookup"), before + 1)
    }

    func testABackgroundedPhoneThatIsNotPlayingRoundsOnlyOnceAnHour() async throws {
        let rig = try await makeRig()
        await rig.model.sceneEnteredBackground()
        let before = rig.calls.total
        await rig.time.advance(by: SyncCadence.phoneIdlePushInterval)
        XCTAssertEqual(rig.calls.total, before, "the five-minute push spacing is not the idle timer: no timer round at five minutes")
        await rig.time.advance(by: SyncCadence.phoneIdleInterval - SyncCadence.phoneIdlePushInterval - 1)
        XCTAssertEqual(rig.calls.total, before, "no round inside the idle hour")
        await rig.time.advance(by: 1)
        XCTAssertGreaterThan(rig.calls.total, before, "one round once the idle hour passes")
    }

    /// An idle push never waits out the idle hour, and the five-minute spacing caps how often a
    /// burst of pushes may round an idle phone — a push-prompted round is not a timer poll.
    func testAnIdlePushPromptsARoundOnTheFiveMinuteSpacingNotTheIdleHour() async throws {
        let rig = try await makeRig()
        await rig.model.sceneEnteredBackground()
        await rig.time.advance(by: 60)
        let polls = rig.calls.count("poll")
        _ = await rig.model.handleSilentPush()
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "the first idle push prompts a round now")
        _ = await rig.model.handleSilentPush()
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "a second push inside the spacing adds no round")
        await rig.time.advance(by: SyncCadence.phoneIdlePushInterval)
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "the idle hour has not passed: no timer round either")
        _ = await rig.model.handleSilentPush()
        XCTAssertEqual(rig.calls.count("poll"), polls + 2, "a push after the spacing rounds again")
        await rig.time.advance(by: SyncCadence.phoneIdleInterval - 1)
        XCTAssertEqual(rig.calls.count("poll"), polls + 2, "a push round restarts the idle timer instead of duplicating it")
        await rig.time.advance(by: 1)
        XCTAssertEqual(rig.calls.count("poll"), polls + 3, "the next periodic round is one hour after the latest push round")
    }

    func testSilentPushReportsAMacSkipThatOnlyChangesNewEpisodeRows() async throws {
        try await assertPushReadsMacSkip(duringFullRead: false)
    }

    func testIdlePushAfterStateReadPicksUpTheMacSkipBeforeReturning() async throws {
        try await assertPushReadsMacSkip(duringFullRead: true)
    }

    private func assertPushReadsMacSkip(duringFullRead: Bool) async throws {
        let rig = try await makeRig()
        let episodeID = try ItemID(rawValue: "pushed-skip")
        let showID = try ItemID(rawValue: "pushed-skip-show")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: rig.server)
        let entry = try LibraryEntry(id: episodeID, kind: .podcastEpisode, sourceID: showID, title: "Skip me", summary: "",
                                     publishedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 600)
        let seed = try await mac.push(changes: [
            PendingLibraryChange(localSeq: 1, change: .source(LibrarySource(id: showID, kind: .podcastFeed, title: "Show")), baseVersion: 0),
            PendingLibraryChange(localSeq: 2, change: .entry(entry), baseVersion: 0),
        ])
        XCTAssertTrue(seed.failures.isEmpty)
        let entryVersion = try XCTUnwrap(seed.acknowledged.first {
            $0.key == LibraryRecordKey(kind: .entry, id: episodeID)
        }?.version)
        await rig.model.refresh(.full)
        XCTAssertEqual(rig.model.newEpisodeRows.map(\.id), [episodeID])

        let queuedBefore = rig.model.queued
        let offersBefore = rig.model.readyOffers
        await rig.model.sceneEnteredBackground()
        let polls = rig.calls.count("poll")
        var earlier: Task<Void, Never>?
        if duringFullRead {
            let entered = expectation(description: "full refresh has read state and is polling offers")
            await rig.roundBarrier.arm(entered)
            earlier = Task { await rig.model.refresh(.quietFull) }
            await waitFor(entered)
        }
        let skippedEntry = try LibraryEntry(id: episodeID, kind: .podcastEpisode, sourceID: showID, title: "Skip me", summary: "",
                                            publishedAt: entry.publishedAt, durationSeconds: 600, removal: .retired,
                                            removedAt: Date(timeIntervalSince1970: 1_700_000_100))
        let skip = try await mac.push(changes: [PendingLibraryChange(
            localSeq: 3, change: .entry(skippedEntry), baseVersion: entryVersion)])
        XCTAssertTrue(skip.failures.isEmpty)

        let push = Task { await rig.model.handleSilentPush() }
        if let earlier {
            for _ in 0..<500 where rig.model.tickState.refreshRequestedPlan == nil { await Task.yield() }
            XCTAssertEqual(rig.model.tickState.refreshRequestedPlan, .quietFull)
            await rig.roundBarrier.finish()
            await earlier.value
        }
        let changed = await push.value
        XCTAssertEqual(rig.calls.count("poll"), polls + (duringFullRead ? 2 : 1))
        XCTAssertTrue(changed, "the push fetch changed the unfiltered New episodes list")
        XCTAssertEqual(rig.model.queued, queuedBefore)
        XCTAssertEqual(rig.model.readyOffers, offersBefore)
        XCTAssertFalse(rig.model.newEpisodeRows.contains { $0.id == episodeID })
    }

    /// A connected, paused car keeps the existing five-minute live check while the phone's UI is
    /// inactive; disconnecting restores the hourly idle cadence. The car check and the idle timer
    /// stay distinct, and active work still wins.
    func testAConnectedPausedCarKeepsTheFiveMinuteCheckAndDisconnectRestoresTheIdleHour() async throws {
        let rig = try await makeRig()
        await rig.model.sceneEnteredBackground()
        rig.model.carSceneConnected()
        for _ in 0..<50 { await Task.yield() }
        await waitFor(rig.timerBarrier.registration(at: rig.time.now.addingTimeInterval(SyncCadence.phoneCarPlayPausedInterval)))
        let before = rig.calls.total
        await rig.time.advance(by: SyncCadence.phoneCarPlayPausedInterval - 1)
        XCTAssertEqual(rig.calls.total, before, "no round inside the paused car's five minutes")
        await rig.time.advance(by: 1)
        XCTAssertGreaterThan(rig.calls.total, before, "a connected, paused car keeps the five-minute live check")
        rig.model.carSceneDisconnected()
        for _ in 0..<50 { await Task.yield() }
        await waitFor(rig.timerBarrier.registration(at: rig.time.now.addingTimeInterval(SyncCadence.phoneIdleInterval)))
        let disconnected = rig.calls.total
        await rig.time.advance(by: SyncCadence.phoneCarPlayPausedInterval)
        XCTAssertEqual(rig.calls.total, disconnected, "disconnect restores the hourly idle cadence: no round at five minutes")
        await rig.time.advance(by: SyncCadence.phoneIdleInterval - SyncCadence.phoneCarPlayPausedInterval)
        XCTAssertGreaterThan(rig.calls.total, disconnected, "one round once the idle hour passes after the disconnect")
    }

    /// Active work keeps the 30 s cadence whatever the car or idle checks would say.
    func testThePhoneComingForwardAroundTheCarAndIdleChecksKeepsTheThirtySecondCadence() async throws {
        let rig = try await makeRig()
        await rig.model.sceneEnteredBackground()
        rig.model.carSceneConnected()
        await rig.model.sceneBecameActive()
        await waitFor(rig.timerBarrier.registration(at: rig.time.now.addingTimeInterval(SyncCadence.tickInterval)))
        let before = rig.calls.total
        await rig.time.advance(by: SyncCadence.tickInterval)
        XCTAssertGreaterThan(rig.calls.total, before, "an active phone rounds at the 30 s cadence, not five minutes or an hour")
        rig.model.carSceneDisconnected()
    }

    func testImmediateCarConnectThenDisconnectKeepsHourlyIdleCadence() async throws {
        let rig = try await makeRig()
        await rig.model.sceneBecameBackground()

        rig.model.carSceneConnected()
        rig.model.carSceneDisconnected()
        XCTAssertFalse(rig.model.tickState.carConnected, "the delegate callback applies disconnect before yielding")
        for _ in 0..<50 { await Task.yield() }
        await waitFor(rig.timerBarrier.registration(at: rig.time.now.addingTimeInterval(SyncCadence.phoneIdleInterval)))

        let polls = rig.calls.count("poll")
        await rig.time.advance(by: SyncCadence.phoneCarPlayPausedInterval)
        XCTAssertEqual(rig.calls.count("poll"), polls, "a stale connect cadence cannot survive the immediate disconnect")
        await rig.time.advance(by: SyncCadence.phoneIdleInterval - SyncCadence.phoneCarPlayPausedInterval)
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "the disconnected phone still receives its hourly idle read")
    }

    /// Foreground recovery: a stale foreground runs its due round at once, and a fresh one does not.
    func testComingForwardAfterABackgroundWakeRunsAFreshRoundOnlyWhenStale() async throws {
        let rig = try await makeRig()
        await rig.model.sceneEnteredBackground()
        // A background wake's quiet full read, through the shared single-flight round.
        await rig.model.refresh(.quietFull)
        let polls = rig.calls.count("poll")
        await rig.model.sceneBecameActive()
        XCTAssertEqual(rig.calls.count("poll"), polls, "the wake just read everything: no redundant round")
        await rig.time.advance(by: SyncCadence.tickInterval + 1)
        await rig.model.sceneBecameActive()
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "a stale foreground is recovered at the active cadence, not the idle hour")
    }

    func testBackgroundWakeJoiningPartialRoundRereadsChangedMacDecisions() async throws {
        let rig = try await makeRig()
        let changedEntry = try ItemID(rawValue: "background-entry")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: rig.server)
        let show = try ItemID(rawValue: "background-show")
        let newEntry = try LibraryEntry(id: changedEntry, kind: .podcastEpisode, sourceID: show, title: "New decision", summary: "",
                                        publishedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 600)
        let initialChanges: [LibraryChange] = [
            .source(LibrarySource(id: show, kind: .podcastFeed, title: "Background Show")),
            .entry(newEntry),
        ]
        let initial = try await mac.push(changes: initialChanges.enumerated().map {
            PendingLibraryChange(localSeq: UInt64($0.offset + 1), change: $0.element, baseVersion: 0)
        })
        XCTAssertTrue(initial.failures.isEmpty)
        let entryVersion = try XCTUnwrap(initial.acknowledged.first {
            $0.key == LibraryRecordKey(kind: .entry, id: changedEntry)
        }?.version)
        await rig.model.refresh(.full)
        XCTAssertEqual(rig.model.newEpisodeRows.map { $0.id.rawValue }, [changedEntry.rawValue],
                       "the phone starts with an undecided, unqueued episode")
        XCTAssertFalse(rig.model.queued.contains { $0.id == changedEntry })

        rig.model.tickState.forceFull = false
        rig.model.tickState.rounds = 0
        let entered = expectation(description: "the existing offer-only round is blocked")
        await rig.roundBarrier.arm(entered)
        let partial = Task { await rig.model.syncRound(.timer) }
        await waitFor(entered)

        let retiredEntry = try LibraryEntry(id: changedEntry, kind: .podcastEpisode, sourceID: show, title: "New decision", summary: "",
                                            publishedAt: newEntry.publishedAt, durationSeconds: 600, removal: .retired,
                                            removedAt: Date(timeIntervalSince1970: 1_700_000_100))
        let retired = try await mac.push(changes: [PendingLibraryChange(
            localSeq: 3, change: .entry(retiredEntry), baseVersion: entryVersion)])
        XCTAssertTrue(retired.failures.isEmpty, "the Mac's versioned retirement leaves queue membership untouched")
        XCTAssertFalse(rig.model.queued.contains { $0.id == changedEntry })

        let successfulReads = rig.model.tickState.stateSyncs
        let wake = Task { await rig.model.backgroundStateRefresh(owner: LibraryBackgroundRefreshRun()) }
        for _ in 0..<500 where rig.model.tickState.refreshRequestedPlan == nil { await Task.yield() }
        XCTAssertEqual(rig.model.tickState.refreshRequestedPlan, .quietFull,
                       "the background join records full-state demand before the partial poll resumes")
        await rig.roundBarrier.finish()
        await partial.value
        let wakeSucceeded = await wake.value
        XCTAssertTrue(wakeSucceeded)

        XCTAssertEqual(rig.model.tickState.stateSyncs, successfulReads + 1)
        XCTAssertFalse(rig.model.newEpisodeRows.contains { $0.id == changedEntry },
                       "the full rerun applies the Mac's retirement without a queue change")
        XCTAssertFalse(rig.model.queued.contains { $0.id == changedEntry })

        let unchangedReads = rig.model.tickState.stateSyncs
        let unchangedWakeSucceeded = await rig.model.backgroundStateRefresh(owner: LibraryBackgroundRefreshRun())
        XCTAssertTrue(unchangedWakeSucceeded, "an unchanged full read is still a successful wake")
        XCTAssertEqual(rig.model.tickState.stateSyncs, unchangedReads + 1)
        XCTAssertFalse(rig.model.newEpisodeRows.contains { $0.id == changedEntry })
    }

    func testBackgroundWakeReportsFailedForcedFullAfterSuccessfulPartial() async throws {
        let rig = try await makeRig()
        let partialPlan = SyncTick.RoundPlan.plan(
            for: .timer, round: SyncCadence.phoneStateEveryRounds, forceFull: false, hasDecisions: false)
        XCTAssertTrue(partialPlan.readsState && partialPlan.readsOffers)
        XCTAssertFalse(partialPlan.isFull, "the scheduled state pass does not force every offer record")

        let entered = expectation(description: "the non-forced state and offers poll is blocked")
        await rig.roundBarrier.arm(entered)
        let partial = Task { await rig.model.refresh(partialPlan) }
        await waitFor(entered)

        let readsBefore = rig.model.tickState.stateSyncs
        let firstWake = Task { await rig.model.backgroundStateRefresh(owner: LibraryBackgroundRefreshRun()) }
        for _ in 0..<500 where rig.model.tickState.refreshRequestedPlan == nil { await Task.yield() }
        XCTAssertEqual(rig.model.tickState.refreshRequestedPlan, .quietFull)
        let secondWake = Task { await rig.model.backgroundStateRefresh(owner: LibraryBackgroundRefreshRun()) }
        for _ in 0..<50 { await Task.yield() }
        rig.limit.arm(afterSuccessfulPolls: 1)
        await rig.roundBarrier.finish()

        await partial.value
        let firstResult = await firstWake.value
        let secondResult = await secondWake.value
        XCTAssertFalse(firstResult, "a successful partial pass cannot make its failed full followup succeed")
        XCTAssertFalse(secondResult, "joiners receive the same failed shared-task result")
        XCTAssertEqual(firstResult, secondResult)
        XCTAssertEqual(rig.model.tickState.stateSyncs, readsBefore + 1,
                       "the partial pass advanced the counter before the required full poll failed")
    }

    func testBackgroundWakeJoiningForegroundFullReadSharesOneLoad() async throws {
        let rig = try await makeRig()
        let successes = rig.model.tickState.stateSyncs
        let polls = rig.calls.count("poll")
        let entered = expectation(description: "the foreground full poll is blocked")
        await rig.roundBarrier.arm(entered)
        let foreground = Task { await rig.model.refresh(.full) }
        await waitFor(entered)

        await rig.time.advance(by: 1)
        let rearmed = rig.timerBarrier.registration(at: rig.time.now.addingTimeInterval(SyncCadence.tickInterval))
        let wake = Task { await rig.model.backgroundStateRefresh(owner: LibraryBackgroundRefreshRun()) }
        await waitFor(rearmed)
        for _ in 0..<50 { await Task.yield() }
        await rig.roundBarrier.finish()
        await foreground.value
        let wakeSucceeded = await wake.value

        XCTAssertTrue(wakeSucceeded, "the wake shares a successful current foreground full read")
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "joining a running full read does not start a second poll")
        XCTAssertEqual(rig.model.tickState.stateSyncs, successes + 1, "unchanged full state still counts as a fresh read")
    }

    func testExpirationCancelsOnlyItsOwnBlockedFetchBeforeAnyCommit() async throws {
        let rig = try await makeRig()
        let run = LibraryBackgroundRefreshRun()
        let successfulReads = rig.model.tickState.stateSyncs
        let entered = expectation(description: "the owned background poll is blocked")
        await rig.roundBarrier.arm(entered)
        let wake = Task { await rig.model.backgroundStateRefresh(owner: run) }
        await waitFor(entered)
        XCTAssertEqual(rig.model.tickState.refreshOwnerID, run.id)

        run.expire()
        rig.model.cancelRefresh(ownedBy: run)
        await rig.roundBarrier.finish()
        let wakeSucceeded = await wake.value
        XCTAssertFalse(wakeSucceeded)
        XCTAssertEqual(rig.model.tickState.stateSyncs, successfulReads, "an expired fetch cannot record a fresh state read")
    }

    func testForegroundJoinerKeepsBackgroundOwnedFetchAliveAfterExpiration() async throws {
        let rig = try await makeRig()
        let run = LibraryBackgroundRefreshRun()
        let successfulReads = rig.model.tickState.stateSyncs
        let entered = expectation(description: "the task-owned poll is blocked")
        await rig.roundBarrier.arm(entered)
        let wake = Task { await rig.model.backgroundStateRefresh(owner: run) }
        await waitFor(entered)
        let foreground = Task { await rig.model.refresh(.quietFull) }
        for _ in 0..<200 where rig.model.tickState.refreshOwnerID != nil { await Task.yield() }
        XCTAssertNil(rig.model.tickState.refreshOwnerID, "foreground use detaches the shared fetch from task cancellation")

        run.expire()
        rig.model.cancelRefresh(ownedBy: run)
        await rig.roundBarrier.finish()
        await foreground.value
        let wakeSucceeded = await wake.value
        XCTAssertFalse(wakeSucceeded)
        XCTAssertEqual(rig.model.tickState.stateSyncs, successfulReads + 1,
                       "the foreground's full join shares one completed read and survives task expiration")
    }

    func testForegroundFullRequestRestartsAfterExpiredFetchDrains() async throws {
        let rig = try await makeRig()
        let run = LibraryBackgroundRefreshRun()
        let successfulReads = rig.model.tickState.stateSyncs
        let polls = rig.calls.count("poll")
        let entered = expectation(description: "the task-owned poll is blocked")
        await rig.roundBarrier.arm(entered)
        let wake = Task { await rig.model.backgroundStateRefresh(owner: run) }
        await waitFor(entered)

        run.expire()
        rig.model.cancelRefresh(ownedBy: run)
        let foreground = Task { await rig.model.refresh(.full) }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "the foreground waits instead of overlapping the draining poll")
        await rig.roundBarrier.finish()

        let wakeSucceeded = await wake.value
        await foreground.value
        XCTAssertFalse(wakeSucceeded)
        XCTAssertEqual(rig.calls.count("poll"), polls + 2,
                       "the foreground waits for the cancelled poll to drain, then starts its own full read")
        XCTAssertEqual(rig.model.tickState.stateSyncs, successfulReads + 1)
    }

    func testForegroundFullRequestAfterExpiredFetchStillHonorsRetryAfter() async throws {
        let rig = try await makeRig()
        let run = LibraryBackgroundRefreshRun()
        let polls = rig.calls.count("poll")
        let entered = expectation(description: "the task-owned poll is blocked")
        await rig.roundBarrier.arm(entered)
        let wake = Task { await rig.model.backgroundStateRefresh(owner: run) }
        await waitFor(entered)

        run.expire()
        rig.model.cancelRefresh(ownedBy: run)
        rig.limit.arm()
        let foreground = Task { await rig.model.refresh(.full) }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "the foreground waits instead of overlapping the draining poll")
        await rig.roundBarrier.finish()

        let wakeSucceeded = await wake.value
        XCTAssertFalse(wakeSucceeded)
        await foreground.value
        XCTAssertNotNil(rig.model.throttleState)
        XCTAssertEqual(rig.calls.count("poll"), polls + 1,
                       "the restarted foreground read does not probe transport before Retry-After")
    }

    func testBackgroundWakeStopsWhenSavedOwnerCannotBeValidated() async throws {
        let rig = try await makeRig()
        let store = try XCTUnwrap(rig.model.store as? InMemoryLibraryStore)
        let prior = await store.state()
        var next = prior
        next.ownerToken = "previous-owner"
        let batch = LibraryChangeBatch(generationID: "fixture", changes: [], token: nil)
        try await store.commit(StagedLibraryBatch(batch: batch, priorState: prior, nextState: next))
        let calls = rig.calls.total

        let succeeded = await rig.model.backgroundStateRefresh(owner: LibraryBackgroundRefreshRun())
        XCTAssertFalse(succeeded)
        XCTAssertEqual(rig.calls.total, calls, "a saved owner without current validation stops before transport work")
    }

    func testBackgroundWakeAndIdlePushStayHeldByThrottleAndAccountReview() async throws {
        let throttled = try await makeRig()
        await throttled.model.sceneEnteredBackground()
        throttled.limit.arm()
        await throttled.model.refresh(.quietFull)
        for _ in 0..<200 where throttled.model.throttleState == nil { await Task.yield() }
        XCTAssertNotNil(throttled.model.throttleState)
        let callsAfterThrottle = throttled.calls.total
        let throttledWakeSucceeded = await throttled.model.backgroundStateRefresh(owner: LibraryBackgroundRefreshRun())
        let throttledPushChanged = await throttled.model.handleSilentPush()
        XCTAssertFalse(throttledWakeSucceeded)
        XCTAssertFalse(throttledPushChanged)
        XCTAssertEqual(throttled.calls.total, callsAfterThrottle, "the hourly wake and idle push do not bypass the retry gate")
        if let tick = throttled.model.tickState.tick { await tick.stop() }
        throttled.model.tickState.tick = nil
        let callsWithoutTick = throttled.calls.total
        let coldPushChanged = await throttled.model.handleSilentPush()
        XCTAssertFalse(coldPushChanged)
        XCTAssertEqual(throttled.calls.total, callsWithoutTick, "a prepared cold-launch push without a tick still honors Retry-After")

        let events = AsyncStream<Void> { $0.finish() }
        let recovery = LibraryAccountRecovery(quarantineEvents: events) { throw RecoveryRefused() }
        let held = try await makeRig(recovery: recovery)
        await held.model.sceneEnteredBackground()
        await held.model.recoverFromAccountChange()
        XCTAssertTrue(held.model.accountQuarantined)
        let callsWhileHeld = held.calls.total
        let heldWakeSucceeded = await held.model.backgroundStateRefresh(owner: LibraryBackgroundRefreshRun())
        let heldPushChanged = await held.model.handleSilentPush()
        XCTAssertFalse(heldWakeSucceeded)
        XCTAssertFalse(heldPushChanged)
        XCTAssertEqual(held.calls.total, callsWhileHeld, "account review holds both background and push refresh")
        XCTAssertNil(held.model.tickState.lastIdlePushRoundAt, "account quarantine does not consume the idle push slot")
    }

    func testSavedReviewHoldDoesNotConsumeIdlePushSpacing() async throws {
        let rig = try await makeRig()
        await rig.model.sceneBecameBackground()
        let store = try XCTUnwrap(rig.model.store as? InMemoryLibraryStore)
        let prior = await store.state()
        var held = prior
        held.reviewHold = true
        try await store.commit(StagedLibraryBatch(
            batch: LibraryChangeBatch(generationID: "fixture", changes: [], token: nil),
            priorState: prior, nextState: held))

        let callsWhileHeld = rig.calls.total
        let refused = await rig.model.handleSilentPush()
        XCTAssertFalse(refused)
        XCTAssertEqual(rig.calls.total, callsWhileHeld)
        XCTAssertNil(rig.model.tickState.lastIdlePushRoundAt, "a saved review hold does not reserve five minutes")

        let beforeRelease = await store.state()
        var released = beforeRelease
        released.reviewHold = false
        try await store.commit(StagedLibraryBatch(
            batch: LibraryChangeBatch(generationID: "fixture", changes: [], token: nil),
            priorState: beforeRelease, nextState: released))

        let polls = rig.calls.count("poll")
        _ = await rig.model.handleSilentPush()
        XCTAssertEqual(rig.calls.count("poll"), polls + 1, "the first push after release is admitted immediately")
        XCTAssertNotNil(rig.model.tickState.lastIdlePushRoundAt)
    }

    private struct RecoveryRefused: Error {}

    func testAlreadyCancelledSleepNeverRegistersALiveTimer() async {
        for seconds in [0.0, 30.0] {
            let time = VirtualTime()
            let gate = AsyncStream<Void>.makeStream()
            let finished = expectation(description: "already-cancelled sleep throws at \(seconds) seconds")
            let sleeper = Task {
                // Cancelling this task ends the stream before sleep starts, so
                // onCancel runs before continuation registration, deterministically.
                for await _ in gate.stream { break }
                do {
                    try await time.sleep(seconds)
                    XCTFail("already-cancelled sleep returned success")
                } catch is CancellationError {
                    // The cancelled nap cannot later wake a timer round.
                } catch { XCTFail("unexpected sleep error: \(error)") }
                finished.fulfill()
            }
            sleeper.cancel()
            gate.continuation.finish()
            let result = await XCTWaiter.fulfillment(of: [finished], timeout: 5)
            XCTAssertEqual(result, .completed, "cancelled sleeper must finish without advancing virtual time")
            // Only a broken fixture needs this cleanup; do not leave its waiter alive.
            if result != .completed { await time.advance(by: seconds) }
            await sleeper.value
        }
    }

    private func waitFor(_ event: XCTestExpectation) async {
        let result = await XCTWaiter.fulfillment(of: [event], timeout: 5)
        XCTAssertEqual(result, .completed, event.expectationDescription)
    }

    func testPullsRestartTheTimerAndAPullDuringARoundJoinsIt() async throws {
        let rig = try await makeRig()
        let tick = try XCTUnwrap(rig.model.tickState.tick)
        let initialNap = rig.timerBarrier.registration(at: rig.time.now.addingTimeInterval(30))
        await waitFor(initialNap)
        await rig.time.advance(by: 20)
        let before = rig.calls.count("poll")
        let entered = expectation(description: "first pull is inside its transport round")
        await rig.roundBarrier.arm(entered)
        let first = Task { await rig.model.pullToRefresh() }
        await waitFor(entered)
        let joinedBefore = await tick.joinedRefreshCount
        let second = Task { await tick.refreshNow() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while await tick.joinedRefreshCount == joinedBefore, clock.now < deadline {
            await Task.yield()
        }
        let joined = await tick.joinedRefreshCount
        XCTAssertEqual(joined, joinedBefore + 1, "the second pull joined the parked round")
        await rig.roundBarrier.finish()
        await first.value
        let outcome = await second.value
        XCTAssertEqual(outcome, .joined)
        XCTAssertEqual(rig.calls.count("poll") - before, 1, "a pull during a round joins it")
        let restartedDeadline = rig.time.now.addingTimeInterval(30)
        let restartedNap = rig.timerBarrier.registration(at: restartedDeadline)
        await waitFor(restartedNap)
        let afterPull = rig.calls.count("poll")
        await rig.time.advance(by: 25)
        XCTAssertEqual(rig.calls.count("poll"), afterPull, "the pull restarted the 30 s timer")
        let nextNap = rig.timerBarrier.registration(after: restartedDeadline)
        await rig.time.advance(by: 10)
        await waitFor(nextNap)
        XCTAssertEqual(rig.calls.count("poll"), afterPull + 1)
        await tick.stop()
    }

    func testAPullWhileRateLimitedSendsNothingAndTheTickWaitsOutTheRetryAfter() async throws {
        let rig = try await makeRig()
        rig.limit.arm()
        await rig.time.advance(by: 31)
        XCTAssertNotNil(rig.model.throttleState, "the limit closed the shared gate")
        let held = rig.calls.total
        await rig.model.pullToRefresh()
        XCTAssertEqual(rig.calls.total, held, "a pull shows the retry state instead of firing")
        await rig.time.advance(by: 100)
        XCTAssertEqual(rig.calls.total, held, "the whole tick holds for the 120 s the server asked for")
    }

    func testADecisionSendsOnceAndItsAnswerWaitsForTheNextRound() async throws {
        let rig = try await makeRig()
        let id = entry
        try await seedStartedEpisode(rig, id)
        await rig.model.start()
        let sentBefore = rig.calls.count("send")
        await rig.model.decide(.removeFromLarder, entryID: id)
        XCTAssertEqual(rig.calls.count("send") - sentBefore, 1, "the action sends its one write at once")
        let polls = rig.calls.count("poll")
        await rig.time.advance(by: 25)
        XCTAssertEqual(rig.calls.count("poll"), polls, "no 5 s poll for the Mac's answer: it waits for the tick")
        await rig.time.advance(by: 10)
        XCTAssertEqual(rig.calls.count("poll"), polls + 1)
    }

    func testEveryPhoneSurfaceReadsTheOneCadence() {
        XCTAssertEqual(LibraryHandoffTiming().observeInterval, SyncCadence.tickInterval)
        XCTAssertEqual(LibraryMediaTiming().pollInterval, .seconds(SyncCadence.tickInterval))
        XCTAssertEqual(SyncCadence.tickInterval, 30)
        XCTAssertEqual(SyncCadence.phoneIdleInterval, 3600, "the idle timer")
        XCTAssertEqual(SyncCadence.phoneIdlePushInterval, 300, "the independent idle push spacing")
        XCTAssertEqual(SyncCadence.phoneCarPlayPausedInterval, 300, "the connected paused-car check")
        XCTAssertEqual(SyncCadence.phoneIdleTimerRoundsPerHour, 1)
        XCTAssertEqual(SyncCadence.phoneIdlePushRoundsPerHour, 12)
    }

    /// A queued, started episode in the library, so a decision on it is offered.
    private func seedStartedEpisode(_ rig: Rig, _ id: ItemID) async throws {
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: rig.server)
        let source = try ItemID(rawValue: "show")
        let changes: [LibraryChange] = [
            .source(LibrarySource(id: source, kind: .podcastFeed, title: "Show")),
            .entry(try LibraryEntry(
                id: id, kind: .podcastEpisode, sourceID: source, title: "Title", summary: "",
                publishedAt: Date(timeIntervalSince1970: 1_600_000_000), durationSeconds: 600, removal: .none, removedAt: nil)),
            .slot(try QueueSlot(entryID: id, sortKey: 0)),
        ]
        let pending = changes.enumerated().map { PendingLibraryChange(localSeq: UInt64($0.offset + 1), change: $0.element, baseVersion: 0) }
        _ = try await mac.push(changes: pending)
        let record = try DevicePlaybackPosition(
            deviceID: "mac", entryID: id, revision: RevisionID(rawValue: "rev-1"), positionSeconds: 30, isPlaying: false, epoch: 1)
        try await mac.publish(record, as: .progress)
        await rig.model.refresh()
    }
}
