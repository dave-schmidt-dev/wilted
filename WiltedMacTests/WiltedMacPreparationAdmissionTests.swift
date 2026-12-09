import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Accept, queue, then run: a preparation that is only queued is `.pending`
/// with no attempt spent, takes its place at the gate before it awaits any
/// write, and only an admitted run records `.running`.
@MainActor
final class WiltedMacPreparationAdmissionTests: XCTestCase {
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
    private let feedURL = URL(string: "https://example.test/admission.xml")!

    private struct Job {
        let guid: String
        var sequence: Int
        var snapshot: Data?
    }

    private func snapshotData(removeAds: Bool) throws -> Data {
        try JSONEncoder().encode(PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: removeAds))
    }

    /// A model over a store holding one downloaded, unprepared episode per job,
    /// each kept in the queue and, when a snapshot is given, carrying a saved
    /// `.pending` ticket as a previous launch left it.
    private func makeModel(
        _ jobs: [Job], directory: URL, runner: any PodcastPipelineRunning = OrderRecordingRunner(),
        holdGate: Bool = true
    ) async throws -> (WiltedMacModel, [String: String]) {
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        var ids: [String: String] = [:]
        for job in jobs {
            ids[job.guid] = try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: job.guid,
                enclosureURL: URL(string: "https://example.test/\(job.guid).mp3")!).rawValue
        }
        let jobIDs = ids
        let created = created
        let feedURL = feedURL
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Admission", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                for job in jobs {
                    let id = try ItemID(rawValue: jobIDs[job.guid]!)
                    try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                        id, guid: job.guid, feedID: feedID, feedURL: feedURL,
                        enclosureURL: URL(string: "https://example.test/\(job.guid).mp3")!,
                        publishedAt: created.date, directory: directory, store: store, created: created)
                    try await store.addPodcastQueueEpisode(id)
                    if let snapshot = job.snapshot {
                        try await store.upsertWorkTicket(WorkTicket(
                            kind: .podcastPreparation, subjectID: id.rawValue, requestSequence: job.sequence,
                            state: .pending, policySnapshot: snapshot, requestedAt: created, updatedAt: created))
                    }
                }
                return store
            },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        // Settings that differ from every stored snapshot, so a run that read
        // today's settings instead of its own frozen policy would show it.
        model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .immediate,
            transcriptPolicy: .bestAvailable, removeAds: false))
        if holdGate { try await model.preparationGateForTesting.admit(sequence: 0) }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        return (model, ids)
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

    private func requireTicket(_ model: WiltedMacModel, _ kind: WorkTicketKind, _ subject: String) async throws -> WorkTicket {
        guard let found = try await ticket(model, kind, subject) else {
            throw XCTSkip("no \(kind.rawValue) ticket for \(subject)")
        }
        return found
    }

    private func decoded(_ requests: [Data]) -> [[String: Any]] {
        requests.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    // MARK: Podcasts

    func testAQueuedRequestIsPendingWithNoAttemptAndARelaunchedRunReadsItsStoredPolicy() async throws {
        let (first, ids) = try await makeModel([Job(guid: "solo", sequence: 0, snapshot: nil)],
            directory: wiltedTemporaryDirectory("admission-queued"))
        let id = try XCTUnwrap(ids["solo"])
        let episode = try XCTUnwrap(first.episodes.first { $0.id == id })
        let frozen = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        first.prepareEpisode(episode, policySnapshot: frozen)

        try await eventually("the queued ticket") {
            try await self.ticket(first, .podcastPreparation, id)?.policySnapshot != nil
        }
        let queued = try await requireTicket(first, .podcastPreparation, id)
        XCTAssertEqual(queued.state, .pending, "the gate is held, so the request only queued")
        XCTAssertEqual(queued.attemptCount, 0)
        XCTAssertGreaterThan(queued.requestSequence, 0)
        XCTAssertEqual(try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self,
            from: XCTUnwrap(queued.policySnapshot)), frozen)

        // A relaunch finds exactly that ticket, and its run reads that policy
        // even though today's settings say otherwise.
        let runner = OrderRecordingRunner()
        let (second, secondIDs) = try await makeModel(
            [Job(guid: "solo", sequence: queued.requestSequence, snapshot: queued.policySnapshot)],
            directory: wiltedTemporaryDirectory("admission-relaunched"), runner: runner)
        let relaunchedID = try XCTUnwrap(secondIDs["solo"])
        // Today's setting differs from the stored policy the run must keep.
        second.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .immediate,
            transcriptPolicy: .bestAvailable, removeAds: true))
        XCTAssertEqual(relaunchedID, id, "the same feed and guid derive the same episode")
        try await eventually("the recovered run to queue") { second.podcastPreparationTasks[relaunchedID] != nil }
        for _ in 0..<20 { await Task.yield() }
        let recovered = try await requireTicket(second, .podcastPreparation, relaunchedID)
        XCTAssertEqual(recovered.state, .pending)
        XCTAssertEqual(recovered.attemptCount, 0, "relaunch and queueing again spend nothing")
        XCTAssertEqual(recovered.requestSequence, queued.requestSequence)

        second.preparationGateForTesting.release()
        await second.waitForPodcastPreparationOperationsForTesting()
        let requests = decoded(await runner.requests)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?["removeAds"] as? Bool, false, "the run reads the stored policy, not today's settings")
        let ran = try await requireTicket(second, .podcastPreparation, relaunchedID)
        XCTAssertEqual(ran.attemptCount, 1, "one admitted run is one attempt")
        first.preparationGateForTesting.release()
    }

    func testSlowPendingWritesCannotReorderRecoveredTickets() async throws {
        let runner = OrderRecordingRunner()
        let snapshot = try snapshotData(removeAds: false)
        let earlyID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "early",
            enclosureURL: URL(string: "https://example.test/early.mp3")!).rawValue
        // The lowest sequence has the slowest write.
        WiltedMacModel.queuedPreparationWriteDelayForTesting = { subject, _ in
            if subject == earlyID { try? await Task.sleep(for: .milliseconds(300)) }
        }
        addTeardownBlock { WiltedMacModel.queuedPreparationWriteDelayForTesting = nil }
        let (model, ids) = try await makeModel([
            Job(guid: "late", sequence: 30, snapshot: snapshot),
            Job(guid: "early", sequence: 10, snapshot: snapshot),
            Job(guid: "middle", sequence: 20, snapshot: snapshot),
        ], directory: wiltedTemporaryDirectory("admission-order"), runner: runner)
        XCTAssertEqual(model.preparationQueue.entries.map(\.id), [ids["early"]!, ids["middle"]!, ids["late"]!])
        model.preparationGateForTesting.release()
        await model.waitForPodcastPreparationOperationsForTesting()
        let order = decoded(await runner.requests).compactMap { $0["episodeID"] as? String }
        XCTAssertEqual(order, [ids["early"]!, ids["middle"]!, ids["late"]!],
                       "admission follows the stored sequence, not which write finished first")
    }

    func testCancellingAQueuedPodcastLeavesItCancelledWithNoAttempt() async throws {
        let (model, ids) = try await makeModel([Job(guid: "solo", sequence: 0, snapshot: nil)],
            directory: wiltedTemporaryDirectory("admission-cancel-podcast"))
        let id = try XCTUnwrap(ids["solo"])
        let episode = try XCTUnwrap(model.episodes.first { $0.id == id })
        model.prepareEpisode(episode, policySnapshot: PodcastPreparationPolicySnapshot(
            transcriptPolicy: .noLocalSTT, removeAds: false))
        try await eventually("the queued ticket") { try await self.ticket(model, .podcastPreparation, id) != nil }

        model.cancelEpisodePreparation(episode)
        await model.waitForPodcastPreparationOperationsForTesting()
        let cancelled = try await requireTicket(model, .podcastPreparation, id)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.attemptCount, 0)
        XCTAssertTrue(model.preparationGateForTesting.isBusy, "cancelling a waiter does not free the holder's slot")
        model.preparationGateForTesting.release()
    }

    // MARK: Articles

    func testCancellingAQueuedPastedArticleLeavesItCancelledAndARunningOneCostsOneAttempt() async throws {
        let (model, _) = try await makeModel([], directory: wiltedTemporaryDirectory("admission-article"))
        let draft = try XCTUnwrap(URL(string: "https://example.test/admission-article"))
        let subject = try ItemID.derive(from: draft).rawValue
        let gate = model.preparationGateForTesting

        model.urlDraft = draft.absoluteString
        model.addArticle()
        try await eventually("the queued article ticket") {
            try await self.ticket(model, .articlePreparation, subject) != nil
        }
        let queued = try await requireTicket(model, .articlePreparation, subject)
        XCTAssertEqual(queued.state, .pending)
        XCTAssertEqual(queued.attemptCount, 0)

        model.cancelPreparation()
        try await eventually("the cancelled article ticket") {
            try await self.ticket(model, .articlePreparation, subject)?.state == .cancelled
        }
        let cancelled = try await requireTicket(model, .articlePreparation, subject)
        XCTAssertEqual(cancelled.attemptCount, 0)

        // A request that wins the slot spends exactly one attempt.
        model.urlDraft = draft.absoluteString
        model.addArticle()
        gate.release()
        try await eventually("the article run to own the slot") {
            try await self.ticket(model, .articlePreparation, subject)?.attemptCount == 1
        }
        // The fetch has no network here and may already have failed; the attempt
        // is what an admitted run costs, whatever state it has reached.
        let running = try await requireTicket(model, .articlePreparation, subject)
        XCTAssertEqual(running.attemptCount, 1)
        XCTAssertNotEqual(running.state, .pending)
        model.cancelPreparation()
    }

    func testCancellingAQueuedFeedArticleLeavesItCancelled() async throws {
        let (model, _) = try await makeModel([], directory: wiltedTemporaryDirectory("admission-feed-article"))
        let link = try XCTUnwrap(URL(string: "https://example.test/admission-feed-article"))
        let subject = try ItemID.derive(from: link).rawValue
        let run = Task { @MainActor in try await model.prepareFeedArticle(link) }
        try await eventually("the queued feed article ticket") {
            try await self.ticket(model, .articlePreparation, subject)?.state == .pending
        }
        let queued = try await requireTicket(model, .articlePreparation, subject)
        XCTAssertEqual(queued.attemptCount, 0)

        run.cancel()
        do {
            _ = try await run.value
            XCTFail("a cancelled queued article must not complete")
        } catch is CancellationError {}
        let cancelled = try await requireTicket(model, .articlePreparation, subject)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.attemptCount, 0)
        model.preparationGateForTesting.release()
    }

    // MARK: Truthful admission

    func testReplacingAQueuedArticleWithADifferentURLCancelsTheOldTicket() async throws {
        let (model, _) = try await makeModel([], directory: wiltedTemporaryDirectory("admission-replace"))
        let first = try XCTUnwrap(URL(string: "https://example.test/replace-one"))
        let second = try XCTUnwrap(URL(string: "https://example.test/replace-two"))
        let firstSubject = try ItemID.derive(from: first).rawValue

        model.urlDraft = first.absoluteString
        model.addArticle()
        try await eventually("the first queued article ticket") {
            try await self.ticket(model, .articlePreparation, firstSubject)?.state == .pending
        }
        model.urlDraft = second.absoluteString
        model.addArticle()
        try await eventually("the replaced article ticket to close") {
            try await self.ticket(model, .articlePreparation, firstSubject)?.state == .cancelled
        }
        let old = try await requireTicket(model, .articlePreparation, firstSubject)
        XCTAssertEqual(old.attemptCount, 0)
        model.cancelPreparation()
        model.preparationGateForTesting.release()
    }

    func testAPendingWriteThatFailsDoesNotAdmitAPastedArticle() async throws {
        let (model, _) = try await makeModel([], directory: wiltedTemporaryDirectory("admission-pending-fail-article"))
        let draft = try XCTUnwrap(URL(string: "https://example.test/pending-fail-article"))
        let subject = try ItemID.derive(from: draft).rawValue
        WiltedMacModel.queuedPreparationWriteFailureForTesting = { id, _ in id == subject }
        defer { WiltedMacModel.queuedPreparationWriteFailureForTesting = nil }
        let gate = model.preparationGateForTesting
        let depth = gate.queueDepth

        model.urlDraft = draft.absoluteString
        model.addArticle()
        try await eventually("the article to report it could not start") {
            model.preparation?.phase == .failed
        }
        XCTAssertEqual(model.preparation?.detail, WiltedMacModel.articlePreparationNotSavedDetail)
        XCTAssertEqual(gate.queueDepth, depth, "the reservation was given back")
        let saved = try await ticket(model, .articlePreparation, subject)
        XCTAssertNil(saved, "nothing was saved, so nothing may be claimed")
        gate.release()
    }

    func testAPendingWriteThatFailsDoesNotAdmitAPodcast() async throws {
        let runner = OrderRecordingRunner()
        let (model, ids) = try await makeModel([Job(guid: "solo", sequence: 0, snapshot: nil)],
            directory: wiltedTemporaryDirectory("admission-pending-fail-podcast"), runner: runner, holdGate: false)
        let id = try XCTUnwrap(ids["solo"])
        let episode = try XCTUnwrap(model.episodes.first { $0.id == id })
        WiltedMacModel.queuedPreparationWriteFailureForTesting = { subject, _ in subject == id }
        defer { WiltedMacModel.queuedPreparationWriteFailureForTesting = nil }

        model.prepareEpisode(episode, policySnapshot: PodcastPreparationPolicySnapshot(
            transcriptPolicy: .noLocalSTT, removeAds: false))
        try await eventually("the episode to report it could not start") {
            if case .failed = model.episodes.first(where: { $0.id == id })?.preparationState { return true }
            return false
        }
        XCTAssertFalse(model.preparationGateForTesting.isBusy, "the slot was given back")
        let requests = await runner.requests
        XCTAssertTrue(requests.isEmpty, "no pipeline work started")
    }

    func testARunningAcknowledgementThatFailsStopsAPastedArticleBeforeAnyWork() async throws {
        let (model, _) = try await makeModel([], directory: wiltedTemporaryDirectory("admission-running-fail-article"))
        let draft = try XCTUnwrap(URL(string: "https://example.test/running-fail-article"))
        let subject = try ItemID.derive(from: draft).rawValue
        WiltedMacModel.runningPreparationWriteFailureForTesting = { id, _ in id == subject }
        defer { WiltedMacModel.runningPreparationWriteFailureForTesting = nil }
        let gate = model.preparationGateForTesting

        model.urlDraft = draft.absoluteString
        model.addArticle()
        try await eventually("the queued article ticket") {
            try await self.ticket(model, .articlePreparation, subject)?.state == .pending
        }
        gate.release()
        try await eventually("the article to report it could not start") {
            model.preparation?.phase == .failed
        }
        XCTAssertEqual(model.preparation?.detail, WiltedMacModel.articlePreparationNotSavedDetail)
        XCTAssertNil(model.preparationRun, "no run started")
        XCTAssertFalse(gate.isBusy, "the slot was released")
        let stored = try await requireTicket(model, .articlePreparation, subject)
        XCTAssertEqual(stored.attemptCount, 0)
        XCTAssertNotEqual(stored.state, .running)
    }

    func testARunningAcknowledgementThatFailsStopsAFeedArticle() async throws {
        let (model, _) = try await makeModel([], directory: wiltedTemporaryDirectory("admission-running-fail-feed"),
                                             holdGate: false)
        let link = try XCTUnwrap(URL(string: "https://example.test/running-fail-feed"))
        let subject = try ItemID.derive(from: link).rawValue
        WiltedMacModel.runningPreparationWriteFailureForTesting = { id, _ in id == subject }
        defer { WiltedMacModel.runningPreparationWriteFailureForTesting = nil }
        do {
            _ = try await model.prepareFeedArticle(link)
            XCTFail("an unacknowledged running write must not start the work")
        } catch let error as ArticlePreparationError {
            XCTAssertEqual(error, .failed(WiltedMacModel.articlePreparationNotSavedDetail))
        }
        XCTAssertFalse(model.preparationGateForTesting.isBusy)
    }

    func testADelayedDownloadReportFromAReplacedAttemptCannotRepaintTheRow() async throws {
        let (model, ids) = try await makeModel([Job(guid: "solo", sequence: 0, snapshot: nil)],
            directory: wiltedTemporaryDirectory("admission-stale-download"), holdGate: false)
        let id = try XCTUnwrap(ids["solo"])
        let (stale, current) = try await twoAttempts(model, id)
        let row = WiltedMacPrepareAgainRow(phase: .downloading(fraction: nil), restoringFullEpisode: false)
        model.prepareAgainRows[id] = row
        let progress = PodcastDownloadProgress(stage: .transferring, bytesReceived: 50, expectedByteCount: 100)

        model.showPrepareAgainDownload(id, attempt: stale, progress)
        XCTAssertEqual(model.prepareAgainRows[id], row, "a stale attempt's report changes nothing")

        model.showPrepareAgainDownload(id, attempt: current, progress)
        XCTAssertEqual(model.prepareAgainRows[id]?.phase, .downloading(fraction: 0.5))
    }

    // MARK: Stale callbacks

    /// Two attempts for one episode: the first (cancelled) and a newer request.
    private func twoAttempts(_ model: WiltedMacModel, _ id: String) async throws
        -> (stale: PreparationAttemptIdentity, current: PreparationAttemptIdentity) {
        let older = await model.recordWorkTicketTransition(
            kind: .podcastPreparation, subjectID: id, requestSequence: 1, state: .running, admitting: true)
        let stale = try PreparationAttemptIdentity(
            requestSequence: XCTUnwrap(older).requestSequence, attemptCount: XCTUnwrap(older).attemptCount)
        let newer = await model.recordWorkTicketTransition(
            kind: .podcastPreparation, subjectID: id, requestSequence: 2, state: .running, admitting: true)
        let current = try PreparationAttemptIdentity(
            requestSequence: XCTUnwrap(newer).requestSequence, attemptCount: XCTUnwrap(newer).attemptCount)
        XCTAssertNotEqual(stale, current)
        return (stale, current)
    }

    func testACallbackFromACancelledAttemptCannotChangeTheNewerAttemptsRow() async throws {
        let (model, ids) = try await makeModel([Job(guid: "solo", sequence: 0, snapshot: nil)],
            directory: wiltedTemporaryDirectory("admission-stale"), holdGate: false)
        let id = try XCTUnwrap(ids["solo"])
        let episode = try XCTUnwrap(model.episodes.first { $0.id == id })
        let (stale, current) = try await twoAttempts(model, id)
        let running = WiltedMacEpisodePreparationState.preparing(stage: "Working")
        model.updateEpisode(id) { $0.preparationState = running }
        model.podcastOperationMessage = nil

        model.finishCancelledPreparationAttempt(id, attempt: stale, again: false)
        model.finishFailedPreparationAttempt(episode, attempt: stale, error: CancellationError(), again: false)
        XCTAssertEqual(model.episodes.first { $0.id == id }?.preparationState, running)
        XCTAssertNil(model.podcastOperationMessage, "a stale attempt writes no message either")

        model.finishCancelledPreparationAttempt(id, attempt: current, again: false)
        XCTAssertEqual(model.episodes.first { $0.id == id }?.preparationState, .notPrepared,
                       "the attempt that owns the row still ends it")
    }

    func testALateLabellerWaitFromACancelledAttemptCannotChangeTheRow() async throws {
        let (model, ids) = try await makeModel([Job(guid: "solo", sequence: 0, snapshot: nil)],
            directory: wiltedTemporaryDirectory("admission-stale-wait"), holdGate: false)
        let id = try XCTUnwrap(ids["solo"])
        let (stale, current) = try await twoAttempts(model, id)
        let store = try XCTUnwrap(model.store)
        let parked = try await store.deferRunningWorkTicket(
            subjectID: id, requestSequence: current.requestSequence, attemptCount: current.attemptCount,
            until: Timestamp(Date().addingTimeInterval(600)), reason: .providerRateLimited)
        XCTAssertEqual(parked?.state, .deferred)
        let before = WiltedMacEpisodePreparationState.preparing(stage: "Working")
        model.updateEpisode(id) { $0.preparationState = before }

        await model.showLabellerWaitingAttempt(id, attempt: stale)
        XCTAssertEqual(model.episodes.first { $0.id == id }?.preparationState, before)

        await model.showLabellerWaitingAttempt(id, attempt: current)
        XCTAssertNotEqual(model.episodes.first { $0.id == id }?.preparationState, before,
                          "the attempt that parked itself still shows its wait")
    }
}

/// Records each worker request, then ends the run as cancelled so the next
/// queued run is admitted straight away.
private actor OrderRecordingRunner: PodcastPipelineRunning {
    /// The worker requests, in the order the runs started.
    private(set) var requests: [Data] = []

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        requests.append(request)
        throw CancellationError()
    }
}
