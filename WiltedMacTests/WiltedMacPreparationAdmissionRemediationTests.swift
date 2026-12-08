import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Admission failures after a request was saved: a running acknowledgement that
/// is not saved, a request replaced or cancelled while that write is in flight,
/// a library refresh that fails after a finished run, and a delayed staging
/// download report from a superseded prepare-again attempt.
@MainActor
final class WiltedMacPreparationAdmissionRemediationTests: XCTestCase {
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
    private let feedURL = URL(string: "https://example.test/remediation.xml")!

    override func tearDown() async throws {
        WiltedMacModel.runningPreparationWriteDelayForTesting = nil
        WiltedMacModel.runningPreparationWriteFailureForTesting = nil
        WiltedMacModel.libraryReloadFailureForTesting = nil
        try await super.tearDown()
    }

    /// A model over a store holding one downloaded, unprepared, queued episode.
    private func makeModel(
        directory: URL, runner: any PodcastPipelineRunning = RemediationRunner(), holdGate: Bool = true
    ) async throws -> (WiltedMacModel, String) {
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let enclosure = URL(string: "https://example.test/solo.mp3")!
        let episodeID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "solo", enclosureURL: enclosure)
        let created = created
        let feedURL = feedURL
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Remediation", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                    episodeID, guid: "solo", feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                    publishedAt: created.date, directory: directory, store: store, created: created)
                try await store.addPodcastQueueEpisode(episodeID)
                return store
            },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        if holdGate { try await model.preparationGateForTesting.admit(sequence: 0) }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        return (model, episodeID.rawValue)
    }

    private func eventually(
        _ description: String, timeout: Duration = .seconds(5), _ condition: () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(description)")
    }

    private func ticket(_ model: WiltedMacModel, _ kind: WorkTicketKind, _ subject: String) async throws -> WorkTicket? {
        try await XCTUnwrap(model.store).workTicket(kind: kind, subjectID: subject)
    }

    private let frozen = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)

    // MARK: Podcast running acknowledgement

    func testAPodcastRunningWriteThatFailsClosesItsPendingTicketSoRecoveryCannotStartIt() async throws {
        let runner = RemediationRunner()
        let (model, id) = try await makeModel(directory: wiltedTemporaryDirectory("remediation-running-fail"), runner: runner)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == id })
        WiltedMacModel.runningPreparationWriteFailureForTesting = { subject, _ in subject == id }

        model.prepareEpisode(episode, policySnapshot: frozen)
        try await eventually("the queued ticket") { try await self.ticket(model, .podcastPreparation, id)?.state == .pending }
        model.preparationGateForTesting.release()
        await model.waitForPodcastPreparationOperationsForTesting()

        let closedTicket = try await ticket(model, .podcastPreparation, id)
        let closed = try XCTUnwrap(closedTicket)
        XCTAssertEqual(closed.state, .failed, "the reported failure must not leave a runnable pending ticket")
        XCTAssertEqual(closed.attemptCount, 0, "no attempt was acknowledged")
        let started = await runner.requests.count
        XCTAssertEqual(started, 0, "no pipeline work started")
        if case .failed = model.episodes.first(where: { $0.id == id })?.preparationState {} else {
            XCTFail("the row says it could not start")
        }
        XCTAssertFalse(model.preparationGateForTesting.isBusy, "the slot was released")

        WiltedMacModel.runningPreparationWriteFailureForTesting = nil
        await model.restorePendingPodcastPreparations(in: try XCTUnwrap(model.store))
        XCTAssertNil(model.podcastPreparationTasks[id], "startup recovery does not start a failed request")
        let afterRecovery = await runner.requests.count
        XCTAssertEqual(afterRecovery, 0)
    }

    // MARK: Article replaced or cancelled during its running write

    private func startHeldArticle(
        _ model: WiltedMacModel, url: URL, subject: String
    ) async throws {
        model.urlDraft = url.absoluteString
        model.addArticle()
        try await eventually("the queued article ticket") {
            try await self.ticket(model, .articlePreparation, subject)?.state == .pending
        }
    }

    func testReplacingAnArticleDuringItsRunningWriteCancelsTheOldTicketAndKeepsTheNewComposer() async throws {
        let (model, _) = try await makeModel(directory: wiltedTemporaryDirectory("remediation-replace"))
        let first = try XCTUnwrap(URL(string: "https://example.test/remediation-first"))
        let second = try XCTUnwrap(URL(string: "https://example.test/remediation-second"))
        let firstID = try ItemID.derive(from: first).rawValue
        let secondID = try ItemID.derive(from: second).rawValue
        let holdFirst = Latch(), reachedFirst = Latch(), holdSecond = Latch()
        WiltedMacModel.runningPreparationWriteDelayForTesting = { subject, _ in
            if subject == firstID { await reachedFirst.open(); await holdFirst.wait() }
            if subject == secondID { await holdSecond.wait() }
        }
        // The old request's acknowledgement also fails, which used to paint the
        // composer "not saved" over whatever replaced it.
        WiltedMacModel.runningPreparationWriteFailureForTesting = { subject, _ in subject == firstID }

        try await startHeldArticle(model, url: first, subject: firstID)
        model.preparationGateForTesting.release()
        await reachedFirst.wait()

        model.urlDraft = second.absoluteString
        model.addArticle()
        let replacement = model.preparation
        await holdFirst.open()

        try await eventually("the old ticket to be closed") {
            try await self.ticket(model, .articlePreparation, firstID)?.state == .cancelled
        }
        XCTAssertEqual(model.articlePreparationURL, second, "the new request still owns the composer")
        XCTAssertNotEqual(model.preparation?.detail, WiltedMacModel.articlePreparationNotSavedDetail)
        XCTAssertNotEqual(model.preparation?.phase, .failed)
        XCTAssertNotEqual(model.preparation?.phase, .cancelled)
        XCTAssertEqual(model.preparation?.phase, replacement?.phase)

        await holdSecond.open()
        model.cancelPreparation()
    }

    func testCancellingAnArticleDuringItsRunningWriteLeavesItsTicketCancelled() async throws {
        let (model, _) = try await makeModel(directory: wiltedTemporaryDirectory("remediation-cancel"))
        let url = try XCTUnwrap(URL(string: "https://example.test/remediation-cancel"))
        let subject = try ItemID.derive(from: url).rawValue
        let hold = Latch(), reached = Latch()
        WiltedMacModel.runningPreparationWriteDelayForTesting = { id, _ in
            if id == subject { await reached.open(); await hold.wait() }
        }
        try await startHeldArticle(model, url: url, subject: subject)
        model.preparationGateForTesting.release()
        await reached.wait()

        model.cancelPreparation()
        await hold.open()
        try await eventually("the running ticket to be closed as cancelled") {
            try await self.ticket(model, .articlePreparation, subject)?.state == .cancelled
        }
        XCTAssertNil(model.preparationRun, "no run was left behind")
        XCTAssertEqual(model.preparation?.phase, .cancelled)
        XCTAssertFalse(model.preparationGateForTesting.isBusy)
    }

    // MARK: Refresh after success

    func testALibraryRefreshThatFailsAfterASuccessfulRunKeepsItsOneTerminalOutcome() async throws {
        let (model, id) = try await makeModel(directory: wiltedTemporaryDirectory("remediation-refresh"), holdGate: false)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == id })
        let running = await model.recordWorkTicketTransition(
            kind: .podcastPreparation, subjectID: id, requestSequence: 1, state: .running, admitting: true)
        let attempt = try PreparationAttemptIdentity(
            requestSequence: XCTUnwrap(running).requestSequence, attemptCount: XCTUnwrap(running).attemptCount)
        WiltedMacModel.libraryReloadFailureForTesting = { true }

        await model.finishSuccessfulPreparation(
            episode: episode, itemID: try ItemID(rawValue: id), summary: "Removed 2 ads",
            requestSequence: 1, attempt: attempt)

        let doneTicket = try await ticket(model, .podcastPreparation, id)
        let done = try XCTUnwrap(doneTicket)
        XCTAssertEqual(done.state, .succeeded)
        if case .failed = model.episodes.first(where: { $0.id == id })?.preparationState {
            XCTFail("a refresh failure must not flip the finished row to failed")
        }
        XCTAssertEqual(model.podcastOperationMessage, "\(episode.title): prepared, but the library could not be refreshed.")
    }

    // MARK: Prepare again, delayed staging report

    func testADelayedStagingDownloadReportFromASupersededPrepareAgainRunCannotRepaintTheRow() async throws {
        let directory = wiltedTemporaryDirectory("remediation-prepare-again")
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let episodeID = try await installPreparedLarderEpisode(
            into: store, directory: directory, suffix: "remediation", durationSeconds: 12)
        let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/larder-admission-remediation.mp3"))
        let stalled = Latch(), release = Latch(), engine = Latch()
        let runner = EngineReachedRunner(reached: engine)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, storeBootstrap: { _ in store },
            podcastDownloadTransportFactory: { StalledDownloadTransport(url: enclosure, stalled: stalled, release: release) },
            podcastMediaValidatorFactory: { StubPodcastMediaValidator(duration: 12) },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let id = episodeID.rawValue
        let episode = try XCTUnwrap(model.episodes.first { $0.id == id })

        model.prepareAgain(episode)
        await stalled.wait()
        // A newer request now owns the episode, and its row says so.
        model.preparationPublicationRequests[id] = WiltedMacPreparationPublication.Request(requestSequence: 9_999)
        let newer = WiltedMacPrepareAgainRow(phase: .downloading(fraction: 0.99))
        model.prepareAgainRows[id] = newer

        await release.open()
        await engine.wait()
        for _ in 0..<50 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.prepareAgainRows[id], newer, "the superseded attempt's delayed reports changed nothing")
        await runner.finish()
        await model.waitForPodcastPreparationOperationsForTesting()
    }
}

/// A one-shot signal a test can wait on and open from another task.
private actor Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor RemediationRunner: PodcastPipelineRunning {
    private(set) var requests: [Data] = []

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        requests.append(request)
        throw CancellationError()
    }
}

/// Signals when the engine is reached, then waits until the test lets it stop.
private actor EngineReachedRunner: PodcastPipelineRunning {
    let reached: Latch
    private let done = Latch()
    init(reached: Latch) { self.reached = reached }

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        await reached.open()
        await done.wait()
        throw CancellationError()
    }

    func finish() async { await done.open() }
}

/// Sends half of the original, stalls until released, then sends the rest.
private struct StalledDownloadTransport: PodcastDownloadTransporting {
    let url: URL
    let stalled: Latch
    let release: Latch

    func events(for url: URL) -> AsyncThrowingStream<PodcastDownloadEvent, Error> {
        let (stalled, release, mediaURL) = (stalled, release, self.url)
        return AsyncThrowingStream { continuation in
            Task {
                continuation.yield(.response(.init(
                    url: mediaURL, statusCode: 200, mediaType: "audio/mpeg", expectedByteCount: 20)))
                continuation.yield(.data(Data(repeating: 1, count: 10)))
                await stalled.open()
                await release.wait()
                continuation.yield(.data(Data(repeating: 2, count: 10)))
                continuation.finish()
            }
        }
    }
}
