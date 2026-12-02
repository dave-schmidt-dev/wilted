import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// How a media request waits for the Mac: by the stage the Mac last reported for it, not one flat limit.
/// The limits are shrunk to milliseconds; each test keeps the limit it is not about far away.
@MainActor
final class LibraryRequestProgressTests: XCTestCase {
    private var rigs: [HandshakeRig] = []
    private let entry = "a"

    override func tearDown() async throws {
        for rig in rigs {
            await rig.model.sceneBecameBackground()
            rig.tearDown()
        }
        rigs = []
    }

    private func timing(
        silence: Duration = .seconds(30), queued: Duration = .seconds(30), sending: Duration = .seconds(30),
        answered: Duration = .seconds(30)
    ) -> LibraryMediaTiming {
        var timing = LibraryMediaTiming(pollInterval: .milliseconds(5), offerTimeout: silence, queuedTimeout: queued,
                                        sendingTimeout: sending, answeredTimeout: answered, watchdog: .seconds(30))
        // A limit now starts a visible wait for the Mac, never a failure; the wait itself is not slept out.
        timing.retrySleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        return timing
    }

    /// Runs `awaitAnswer` on `time`: its limits and looks move only when the test advances the clock, one
    /// 100 ms look at a time, so a long limit costs a few steps rather than real seconds.
    private func virtual(_ timing: LibraryMediaTiming, _ time: VirtualTime) -> LibraryMediaTiming {
        var timing = timing
        let base = ContinuousClock.now, start = time.now
        timing.pollInterval = .milliseconds(100)
        timing.awaitNow = { base.advanced(by: .seconds(time.now.timeIntervalSince(start))) }
        timing.awaitSleep = { duration in
            let parts = duration.components
            try await time.sleep(Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }
        return timing
    }

    /// Moves virtual time a look at a time until `condition` holds (at most 10 virtual seconds).
    private func advance(_ time: VirtualTime, until condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { await time.advance(by: 0.1) }
    }

    /// Waits for the row to say it is waiting for the Mac, with the time it checks again.
    private func waitsOnTheMac(_ rig: HandshakeRig) async throws {
        try await rig.eventually("the row waits for the Mac") {
            rig.model.mediaState(for: rig.id(self.entry)).statusText().hasPrefix("Waiting for the Mac, checking again at")
        }
        XCTAssertTrue(rig.model.mediaState(for: rig.id(entry)).isInFlight, "Cancel stays available while waiting")
    }

    private func makeRig(_ timing: LibraryMediaTiming, realClock: Bool = false) async throws -> HandshakeRig {
        let rig = try HandshakeRig(timing: timing, realClock: realClock)
        rigs.append(rig)
        try await rig.queue(entry)
        return rig
    }

    private func request(_ rig: HandshakeRig) async throws -> String {
        rig.model.performMediaAction(.request, entryID: rig.id(entry))
        return try await rig.requestIntentID(entry)
    }

    private func stage(_ rig: HandshakeRig) -> LibraryMediaRequestStage? {
        if case let .requested(_, _, stage) = rig.model.mediaState(for: rig.id(entry)) { return stage }
        return nil
    }

    // MARK: each stage's limit

    /// Was `testNoStatusFailsAsMacNotAnsweringAfterTheSilenceLimit`: silence is a wait, not a failure.
    func testNoStatusWaitsForTheMacAfterTheSilenceLimit() async throws {
        let rig = try await makeRig(timing(silence: .milliseconds(150)))
        let started = ContinuousClock.now
        rig.model.performMediaAction(.request, entryID: rig.id(entry))
        try await waitsOnTheMac(rig)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(150))
    }

    func testAReceivedRequestKeepsWaitingPastTheSilenceLimit() async throws {
        let time = VirtualTime()
        let rig = try await makeRig(virtual(timing(silence: .milliseconds(300)), time))
        let intent = try await request(rig)
        try await rig.macReports(.received, intentID: intent, entry: entry)
        await advance(time) { self.stage(rig) == .queued }
        XCTAssertEqual(stage(rig), .queued, "the row says queued")

        await time.advance(by: 0.9) // three times the silence limit
        XCTAssertEqual(stage(rig), .queued, "in line on the Mac is not silence")
        XCTAssertTrue(rig.model.mediaState(for: rig.id(entry)).isInFlight)

        try await rig.macPublishesAudio(entry)
        await advance(time) { rig.model.mediaState(for: rig.id(self.entry)) == .onPhone }
        await rig.model.waitForMedia(entryID: rig.id(entry))
        XCTAssertEqual(rig.model.mediaState(for: rig.id(entry)), .onPhone, "and the offer still completes it")
    }

    /// Was `testAReceivedRequestFailsOnlyAfterTheQueuedLimitWithNoStageChange`.
    func testAReceivedRequestWaitsForTheMacOnlyAfterTheQueuedLimitWithNoStageChange() async throws {
        let rig = try await makeRig(timing(queued: .milliseconds(300)))
        let intent = try await request(rig)
        let started = ContinuousClock.now
        try await rig.macReports(.received, intentID: intent, entry: entry)
        try await waitsOnTheMac(rig)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(300))
    }

    func testASendingRequestShowsItAndKeepsWaitingPastTheSilenceLimit() async throws {
        let time = VirtualTime()
        let rig = try await makeRig(virtual(timing(silence: .milliseconds(300)), time))
        let intent = try await request(rig)
        try await rig.macReports(.sending, intentID: intent, entry: entry)
        await advance(time) { self.stage(rig) == .sending }
        XCTAssertEqual(stage(rig), .sending, "the row says the Mac is sending")

        await time.advance(by: 0.9)
        XCTAssertEqual(stage(rig), .sending)

        try await rig.macPublishesAudio(entry)
        await advance(time) { rig.model.mediaState(for: rig.id(self.entry)) == .onPhone }
        await rig.model.waitForMedia(entryID: rig.id(entry))
        XCTAssertEqual(rig.model.mediaState(for: rig.id(entry)), .onPhone)
    }

    /// Was `testASendingRequestFailsAfterTheSendingLimit`.
    func testASendingRequestWaitsForTheMacAfterTheSendingLimit() async throws {
        let rig = try await makeRig(timing(sending: .milliseconds(300)))
        let intent = try await request(rig)
        let started = ContinuousClock.now
        try await rig.macReports(.sending, intentID: intent, entry: entry)
        try await waitsOnTheMac(rig)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(300))
    }

    func testAFailedStageEndsAtOnceWithTheMacsOwnWords() async throws {
        let rig = try await makeRig(timing())
        let intent = try await request(rig)
        try await rig.macReports(.failed, intentID: intent, entry: entry, detail: "The audio is no longer on this Mac.")
        await rig.model.waitForMedia(entryID: rig.id(entry))

        XCTAssertEqual(rig.model.mediaState(for: rig.id(entry)), .failed("The audio is no longer on this Mac."))
    }

    func testAFailedStageWithoutWordsUsesTheGenericSentence() async throws {
        for detail in [nil, "  \n "] as [String?] {
            let rig = try await makeRig(timing())
            let intent = try await request(rig)
            try await rig.macReports(.failed, intentID: intent, entry: entry, detail: detail)
            await rig.model.waitForMedia(entryID: rig.id(entry))
            XCTAssertEqual(rig.model.mediaState(for: rig.id(entry)), .failed(LibraryAppModel.text(for: MediaFetchFailure.other)))
        }
    }

    /// Was `testAnAnsweredRequestWaitsForTheOfferThenFailsAfterTheAnsweredLimit`.
    func testAnAnsweredRequestWaitsForTheOfferThenWaitsForTheMacAfterTheAnsweredLimit() async throws {
        let rig = try await makeRig(timing(answered: .milliseconds(300)))
        let intent = try await request(rig)
        let started = ContinuousClock.now
        try await rig.macReports(.answered, intentID: intent, entry: entry)
        try await waitsOnTheMac(rig)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(300))
    }

    func testAnAnsweredRequestProceedsOnceTheOfferIsSeen() async throws {
        let rig = try await makeRig(timing(answered: .seconds(30)))
        let intent = try await request(rig)
        try await rig.macReports(.answered, intentID: intent, entry: entry)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(rig.model.mediaState(for: rig.id(entry)).isInFlight)
        try await rig.macPublishesAudio(entry)
        await rig.model.waitForMedia(entryID: rig.id(entry))
        XCTAssertEqual(rig.model.mediaState(for: rig.id(entry)), .onPhone)
    }

    func testAStatusForAnotherRequestIsIgnored() async throws {
        let rig = try await makeRig(timing(silence: .milliseconds(200)))
        let intent = try await request(rig)
        try await rig.macReports(.received, intentID: intent + "-other", entry: entry)
        try await waitsOnTheMac(rig) // no status for this request: silence
    }

    func testALaterStageIsNeverReplacedByAnEarlierOne() async throws {
        let rig = try await makeRig(timing(silence: .milliseconds(300)))
        let intent = try await request(rig)
        try await rig.macReports(.sending, intentID: intent, entry: entry)
        try await rig.eventually("the row says the Mac is sending") { self.stage(rig) == .sending }
        // A stale copy of the record that says an earlier stage: the phone never steps back.
        try await rig.macReports(.received, intentID: intent, entry: entry)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(stage(rig), .sending)
    }

    // MARK: while the sync tick runs

    func testRoundsFeedTheWaitAndTheRequestMakesNoReadsOfItsOwnBeforeHalfway() async throws {
        let rig = try await makeRig(timing(silence: .seconds(30)), realClock: true)
        await rig.model.sceneBecameActive()
        await rig.model.start()
        let offerReads = rig.probe.directOfferReads, linkReads = rig.probe.directLinkReads

        let intent = try await request(rig)
        try await rig.macReports(.received, intentID: intent, entry: entry)
        await rig.model.refresh() // what the tick's next round does
        try await rig.eventually("the round's link read reaches the row") { self.stage(rig) == .queued }

        try await rig.macPublishesAudio(entry)
        await rig.model.refresh()
        await rig.model.waitForMedia(entryID: rig.id(entry))
        XCTAssertEqual(rig.model.mediaState(for: rig.id(entry)), .onPhone)
        XCTAssertEqual(rig.probe.directOfferReads, offerReads, "the rounds read the offers; the request read none itself")
        XCTAssertEqual(rig.probe.directLinkReads, linkReads, "nor the link")
    }

    func testOneDirectReadOfTheOffersAndTheLinkAtHalfwayThroughTheSilenceLimit() async throws {
        let time = VirtualTime()
        let rig = try await makeRig(virtual(timing(silence: .milliseconds(800)), time), realClock: true)
        await rig.model.sceneBecameActive()
        await rig.model.start()
        let offerReads = rig.probe.directOfferReads, linkReads = rig.probe.directLinkReads

        let intent = try await request(rig)
        try await rig.macReports(.received, intentID: intent, entry: entry) // no round runs: only the recheck can see it
        await advance(time) { self.stage(rig) == .queued }
        XCTAssertEqual(stage(rig), .queued, "the halfway recheck finds the stage")
        await time.advance(by: 0.6) // now past the 800 ms silence limit
        XCTAssertEqual(rig.probe.directOfferReads - offerReads, 1, "one recheck of the offers")
        XCTAssertEqual(rig.probe.directLinkReads - linkReads, 1, "and of the link")
        XCTAssertEqual(stage(rig), .queued, "received outlasts the 800 ms silence limit")
    }

    func testAnAnsweredRequestGetsOneDirectReadOfTheOffersWhenTheRoundsMissIt() async throws {
        let time = VirtualTime()
        let rig = try await makeRig(virtual(timing(silence: .seconds(1), answered: .milliseconds(600)), time), realClock: true)
        await rig.model.sceneBecameActive()
        await rig.model.start()

        let intent = try await request(rig)
        try await rig.macReports(.answered, intentID: intent, entry: entry)
        // The halfway recheck (0.5 s) learns the stage; the offer shows up only after it, and no round runs.
        await time.advance(by: 0.7)
        try await rig.macPublishesAudio(entry)
        await advance(time) { rig.model.mediaState(for: rig.id(self.entry)) == .onPhone }
        await rig.model.waitForMedia(entryID: rig.id(entry))
        XCTAssertEqual(rig.model.mediaState(for: rig.id(entry)), .onPhone, "the read when the answered limit ends finds it")
    }

    // MARK: wording

    func testEachStageHasItsOwnStatusText() {
        let since = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(LibraryMediaState.requested(since: since).statusText(elapsed: 5), "Sent to Mac · 00:05")
        XCTAssertEqual(LibraryMediaState.requested(since: since, stage: .queued).statusText(elapsed: 65), "Queued on Mac · 01:05")
        XCTAssertEqual(LibraryMediaState.requested(since: since, stage: .sending).statusText(elapsed: 125), "Mac is sending · 02:05")
        XCTAssertEqual(
            LibraryMediaState.requested(since: since, retry: LibraryMediaRetry(attempt: 2, attempts: 3), stage: .sending).statusText(elapsed: 9),
            "Retrying (2 of 3)", "a retry keeps its own wording")
    }

    func testEveryStageKeepsTheRequestInFlightAndCancellable() {
        let since = Date(timeIntervalSince1970: 1_000)
        for stage in [LibraryMediaRequestStage.sent, .queued, .sending] {
            XCTAssertTrue(LibraryMediaState.requested(since: since, stage: stage).isInFlight)
            XCTAssertEqual(LibraryMediaState.requested(since: since, stage: stage).startedAt, since)
        }
    }

    func testTheDefaultLimitsAreTheAgreedOnes() {
        let timing = LibraryMediaTiming()
        XCTAssertEqual(timing.offerTimeout, .seconds(360), "silence: the Mac's longest iCloud hold plus two rounds")
        XCTAssertEqual(timing.queuedTimeout, .seconds(30 * 60))
        XCTAssertEqual(timing.sendingTimeout, .seconds(15 * 60))
        XCTAssertEqual(timing.answeredTimeout, .seconds(120))
    }
}
