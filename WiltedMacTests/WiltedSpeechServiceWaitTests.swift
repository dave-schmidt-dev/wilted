import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// W-INV-056 on the Mac: a speech service that stays down parks a preparation, and
/// only the recurring probe resumes it. Fake worker and fake probe only.
@MainActor
final class WiltedSpeechServiceWaitTests: XCTestCase {
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
    private let cloudImageDigest = "sha256:" + String(repeating: "b", count: 64)

    private func writeCloudConfig(in directory: URL) throws {
        let document: [String: Any] = [
            "version": 1, "project": "wilted-test-project", "region": "us-central1",
            "bucket": "wilted-transcription-wilted-test-project", "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-project.iam.gserviceaccount.com",
            "imageDigest": cloudImageDigest,
        ]
        let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// One downloaded episode (`name`) per job, a ticket row per job, and a model bootstrapped over them.
    private func fixture(
        _ jobs: [(name: String, prepared: Bool)], runner: SpeechFakeRunner,
        cloudConfigured: Bool = false,
        tickets: @escaping @Sendable ([String: String]) -> [WorkTicket] = { _ in [] }
    ) async throws -> (WiltedMacModel, LocalLibraryStore, [String: String]) {
        let directory = wiltedTemporaryDirectory("speech-service-wait")
        if cloudConfigured { try writeCloudConfig(in: directory) }
        let feedURL = URL(string: "https://example.test/speech-service-wait.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        var ids: [String: String] = [:]
        for job in jobs {
            ids[job.name] = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: job.name,
                enclosureURL: URL(string: "https://example.test/\(job.name).mp3")!).rawValue
        }
        let jobIDs = ids
        let created = created
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL,
                    title: "Speech wait", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                for job in jobs {
                    let id = try ItemID(rawValue: jobIDs[job.name]!)
                    let enclosure = URL(string: "https://example.test/\(job.name).mp3")!
                    if job.prepared {
                        try await WiltedMacModelTests.addReadyEpisode(id, guid: job.name, feedID: feedID,
                            feedURL: feedURL, enclosureURL: enclosure, publishedAt: created.date,
                            directory: directory, store: store, created: created)
                    } else {
                        try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(id, guid: job.name,
                            feedID: feedID, feedURL: feedURL, enclosureURL: enclosure, publishedAt: created.date,
                            directory: directory, store: store, created: created)
                    }
                }
                for ticket in tickets(jobIDs) { try await store.upsertWorkTicket(ticket) }
                return store
            }, podcastDownloadTransportFactory: {
                FailingPodcastDownloadTransport(enclosureURL: URL(string: "https://example.test/x.mp3")!, statusCode: 404)
            }, podcastPipelineRunnerFactory: { runner }, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(WiltedAutomationSettings(refreshPolicy: .manual, downloadPolicy: .manual,
            processingPolicy: .manual, transcriptPolicy: .noLocalSTT, removeAds: false))
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        model.stopAutomationTicker()
        return (model, try XCTUnwrap(model.store), ids)
    }

    private func ticket(_ id: String, _ store: LocalLibraryStore) async throws -> WorkTicket {
        let found = try await store.workTicket(kind: .podcastPreparation, subjectID: id)
        return try XCTUnwrap(found)
    }

    private func episode(_ id: String, _ model: WiltedMacModel) throws -> WiltedMacEpisode {
        try XCTUnwrap(model.episodes.first { $0.id == id })
    }

    private var probeSlot: String { WiltedMacModel.speechServiceProbeTimerKey }

    /// Runs one manual Prepare against a down service and returns its parked ticket.
    private func parkManually(
        _ id: String, _ model: WiltedMacModel, _ store: LocalLibraryStore
    ) async throws -> WorkTicket {
        model.prepareEpisode(try episode(id, model))
        await model.waitForPodcastPreparationOperationsForTesting()
        return try await ticket(id, store)
    }

    func testManualPrepareParksThenResumesOnProbeSuccessWithANewAttempt() async throws {
        let runner = SpeechFakeRunner()
        let (model, store, ids) = try await fixture([("manual", false)], runner: runner)
        let id = try XCTUnwrap(ids["manual"])
        let parked = try await parkManually(id, model, store)

        XCTAssertEqual(parked.state, .deferred)
        XCTAssertEqual(parked.failureKind, "speech-service-waiting")
        XCTAssertEqual(parked.attemptCount, 1)
        XCTAssertEqual(parked.serviceWaitCount, 1)
        XCTAssertNil(parked.deferralCount)
        XCTAssertNil(LabellingWait(parked))
        XCTAssertEqual(try episode(id, model).preparationState,
                       .preparing(stage: WiltedMacModel.speechServiceWaitingStage))
        XCTAssertNotNil(model.speechServiceWaitHelp(for: id))
        XCTAssertNotNil(model.preparationRetryTimers[probeSlot], "the recurring probe is armed")
        let journal = try await store.preparationJournal(for: PodcastPreparationPipeline.requestID(for: try ItemID(rawValue: id)))
        XCTAssertFalse(journal.contains { $0.status.stage == .failed }, "no failed journal row")

        // The probe says the service is still down: nothing resumes.
        let due = Date().addingTimeInterval(400)
        await model.runSpeechServiceProbeTick(at: due)
        let stillParked = try await ticket(id, store)
        XCTAssertEqual(stillParked, parked)
        let probesWhileDown = await runner.probes
        XCTAssertEqual(probesWhileDown, 1)

        // Before its five minutes are up the ticket is not even probed.
        await runner.set(probeUp: true, workerDown: false)
        await model.runSpeechServiceProbeTick(at: Date())
        let notDue = await runner.probes
        XCTAssertEqual(notDue, 1)

        await model.runSpeechServiceProbeTick(at: due)
        await model.waitForPodcastPreparationOperationsForTesting()
        let resumed = try await ticket(id, store)
        XCTAssertEqual(resumed.state, .succeeded)
        XCTAssertEqual(resumed.attemptCount, 2, "a resume takes a new attempt identity")
        XCTAssertEqual(resumed.requestSequence, parked.requestSequence)
        XCTAssertNil(resumed.failureKind)
        XCTAssertNil(resumed.nextEligibleAt)
        XCTAssertTrue(try episode(id, model).preparationState.isPrepared)
        XCTAssertNil(model.speechServiceWaitHelp(for: id))
    }

    func testParkedSpeechWaitResumesOnCloudWhileLocalServiceStaysUnavailable() async throws {
        let runner = SpeechFakeRunner()
        let (model, store, ids) = try await fixture(
            [("cloud-resume", false)], runner: runner, cloudConfigured: true)
        model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .manual,
            transcriptPolicy: .alwaysTranscribe, removeAds: false))
        let id = try XCTUnwrap(ids["cloud-resume"])
        let parked = try await parkManually(id, model, store)

        XCTAssertEqual(parked.state, .deferred)
        XCTAssertEqual(parked.failureKind, "speech-service-waiting")
        XCTAssertEqual(parked.attemptCount, 1)

        await model.selectTranscriptionModel(.cloud)
        await model.waitForPodcastPreparationOperationsForTesting()

        let resumed = try await ticket(id, store)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cloud)
        XCTAssertEqual(resumed.state, .succeeded)
        XCTAssertEqual(resumed.attemptCount, 2, "Cloud admission starts one new attempt")
        XCTAssertEqual(resumed.serviceWaitCount, 1)
        let starts = await runner.workerStarts
        let probes = await runner.probes
        XCTAssertEqual(starts, 2, "the local wait and one Cloud request both reach the worker")
        XCTAssertEqual(probes, 0, "selecting Cloud does not wait for local-service recovery")
        let requests = await runner.workerRequests
        let cloudRequests = requests.filter { $0.cloudImageDigest != nil }
        XCTAssertEqual(cloudRequests.count, 1, "exactly one resumed request selects Cloud")
        let cloudRequest = try XCTUnwrap(cloudRequests.first)
        XCTAssertEqual(cloudRequest.transcriptPolicy, PodcastTranscriptPolicy.alwaysTranscribe.rawValue)
        XCTAssertEqual(cloudRequest.allowSpeechToText, true)
        XCTAssertEqual(cloudRequest.alignedTranscriptModel, PodcastTranscriptionModel.cloudModelID)
        XCTAssertEqual(cloudRequest.cloudImageDigest, cloudImageDigest)
        let transcript = try await store.latestTranscript(for: try ItemID(rawValue: id))
        XCTAssertEqual(transcript?.text, CloudSpeechTestRequest.text)
        XCTAssertEqual(transcript?.timing, .aligned)
        XCTAssertEqual(transcript?.cues?.map(\.text), [CloudSpeechTestRequest.text])
    }

    func testImmediateAutomaticRunParksAndResumesOnProbeSuccess() async throws {
        let runner = SpeechFakeRunner()
        let (model, store, ids) = try await fixture([("immediate", false)], runner: runner)
        let id = try XCTUnwrap(ids["immediate"])
        let snapshot = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        XCTAssertTrue(model.prepareEpisode(try episode(id, model), policySnapshot: snapshot,
                                           automatic: true, processingPolicy: .immediate))
        await model.waitForPodcastPreparationOperationsForTesting()
        let parked = try await ticket(id, store)
        XCTAssertEqual(parked.state, .deferred)
        XCTAssertTrue(parked.isSpeechServiceWaiting)

        // The ordinary auto-start pass never dispatches it, however late.
        model.startEligibleAutomaticPreparations(at: Date().addingTimeInterval(86_400))
        await model.waitForPodcastPreparationOperationsForTesting()
        let afterPass = await runner.workerStarts
        XCTAssertEqual(afterPass, 1)
        let afterPassTicket = try await ticket(id, store)
        XCTAssertEqual(afterPassTicket, parked)

        await runner.set(probeUp: true, workerDown: false)
        await model.runSpeechServiceProbeTick(at: Date().addingTimeInterval(400))
        await model.waitForPodcastPreparationOperationsForTesting()
        let resumed = try await ticket(id, store)
        XCTAssertEqual(resumed.state, .succeeded)
        XCTAssertEqual(resumed.attemptCount, 2)
    }

    func testRelaunchRetryTimerAndAutoStartLeaveItParkedAndTheProbeResumesIt() async throws {
        let runner = SpeechFakeRunner()
        let (model, store, ids) = try await fixture([("relaunch", false)], runner: runner)
        let id = try XCTUnwrap(ids["relaunch"])
        let parked = try await parkManually(id, model, store)
        let startsBefore = await runner.workerStarts

        let relaunched = WiltedMacModel(arguments: [], stateDirectoryOverride: model.libraryURL.deletingLastPathComponent(),
            podcastPipelineRunnerFactory: { runner }, preferences: model.preferences)
        addTeardownBlock { await relaunched.close() }
        await model.close()
        relaunched.startStoreBootstrap()
        await relaunched.waitForStoreBootstrap()
        relaunched.stopAutomationTicker()
        let reopened = try XCTUnwrap(relaunched.store)

        await relaunched.waitForPodcastPreparationOperationsForTesting()
        XCTAssertTrue(relaunched.podcastPreparationTasks.isEmpty, "recovery never dispatches it")
        let afterRelaunch = try await ticket(id, reopened)
        XCTAssertEqual(afterRelaunch, parked)
        XCTAssertEqual(try episode(id, relaunched).preparationState,
                       .preparing(stage: WiltedMacModel.speechServiceWaitingStage), "its waiting row is projected")
        XCTAssertTrue(relaunched.preparationQueue.entries.contains { $0.id == id }, "Cancel stays reachable")
        XCTAssertNotNil(relaunched.preparationRetryTimers[probeSlot], "the relaunched model arms the probe")

        // Neither the retry timer's resume path nor the auto-start pass may run it.
        relaunched.scheduleNonOffPeakPreparationRetry(
            subjectID: id, requestSequence: parked.requestSequence, notBefore: Date().addingTimeInterval(-1))
        relaunched.startEligibleAutomaticPreparations(at: Date().addingTimeInterval(86_400))
        try await Task.sleep(for: .milliseconds(200))
        await relaunched.waitForPodcastPreparationOperationsForTesting()
        let stillParked = try await ticket(id, reopened)
        XCTAssertEqual(stillParked, parked)
        let startsAfter = await runner.workerStarts
        XCTAssertEqual(startsAfter, startsBefore)

        // Only the probe does, and under Manual automation settings too.
        await runner.set(probeUp: true, workerDown: false)
        await relaunched.runSpeechServiceProbeTick(at: Date().addingTimeInterval(400))
        await relaunched.waitForPodcastPreparationOperationsForTesting()
        let resumed = try await ticket(id, reopened)
        XCTAssertEqual(resumed.state, .succeeded)
        XCTAssertEqual(resumed.attemptCount, 2)
    }

    func testThreeWaitsNeverFailATicketOnTheCap() async throws {
        let runner = SpeechFakeRunner()
        let (model, store, ids) = try await fixture([("capped", false)], runner: runner)
        let id = try XCTUnwrap(ids["capped"])
        var current = try await parkManually(id, model, store)
        XCTAssertEqual(current.serviceWaitCount, 1)
        await runner.set(probeUp: true, workerDown: true)
        for round in 2...3 {
            await model.runSpeechServiceProbeTick(at: Date().addingTimeInterval(400))
            await model.waitForPodcastPreparationOperationsForTesting()
            current = try await ticket(id, store)
            XCTAssertEqual(current.state, .deferred, "wait \(round) parks again")
            XCTAssertEqual(current.serviceWaitCount, round)
            XCTAssertEqual(current.attemptCount, round, "attempts stay monotonic")
        }
        XCTAssertGreaterThanOrEqual(current.attemptCount, WorkTicket.maximumPreparationWorkerAttempts)
        XCTAssertEqual(current.cappedAttemptCount, 0)
        await runner.set(probeUp: true, workerDown: false)
        await model.runSpeechServiceProbeTick(at: Date().addingTimeInterval(400))
        await model.waitForPodcastPreparationOperationsForTesting()
        let finished = try await ticket(id, store)
        XCTAssertEqual(finished.state, .succeeded, "a fourth run still happens after three waits")
        XCTAssertEqual(finished.attemptCount, 4)
    }

    func testAnOffPeakMemberIsNotResumedByTheProbeOutsideItsWindow() async throws {
        let runner = SpeechFakeRunner()
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: WiltedAutomationLocalTime(hour: 4, minute: 0)!, end: WiltedAutomationLocalTime(hour: 5, minute: 0)!))
        let processing = try JSONEncoder().encode(WiltedAutomationProcessingPolicy.offPeak(window))
        let snapshot = try JSONEncoder().encode(PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false))
        let created = created
        let waiting = Timestamp(Date().addingTimeInterval(300))
        let (model, store, ids) = try await fixture([("offpeak", false)], runner: runner, tickets: { ids in
            [WorkTicket(kind: .podcastPreparation, subjectID: ids["offpeak"]!, requestSequence: 5, state: .deferred,
                        attemptCount: 1, failureKind: "speech-service-waiting", nextEligibleAt: waiting,
                        policySnapshot: snapshot, processingPolicy: processing, requestedAt: created,
                        updatedAt: created, serviceWaitCount: 1)]
        })
        let id = try XCTUnwrap(ids["offpeak"])
        let before = try await ticket(id, store)
        await runner.set(probeUp: true, workerDown: false)
        await model.runSpeechServiceProbeTick(at: Date().addingTimeInterval(86_400))
        await model.waitForPodcastPreparationOperationsForTesting()
        let afterTick = try await ticket(id, store)
        XCTAssertEqual(afterTick, before, "the probe never resumes an Off-peak member")
        let probes = await runner.probes
        let starts = await runner.workerStarts
        XCTAssertEqual(probes, 0, "an Off-peak member does not even trigger a probe")
        XCTAssertEqual(starts, 0)
        XCTAssertNil(model.preparationRetryTimers[probeSlot], "an Off-peak member never arms the probe")
        XCTAssertEqual(try episode(id, model).preparationState,
                       .preparing(stage: WiltedMacModel.speechServiceWaitingStage))
    }

    func testPrepareAgainEndsCancelledKeepingTheReadyAudioAndWritesNoFailedRow() async throws {
        let runner = SpeechFakeRunner()
        let (model, store, ids) = try await fixture([("again", true)], runner: runner)
        let id = try XCTUnwrap(ids["again"])
        let snapshot = PodcastPreparationPolicySnapshot(transcriptPolicy: .alwaysTranscribe, removeAds: false)
        XCTAssertTrue(model.prepareEpisode(try episode(id, model), policySnapshot: snapshot, keepsReady: true))
        await model.waitForPodcastPreparationOperationsForTesting()

        let ended = try await ticket(id, store)
        XCTAssertEqual(ended.state, .cancelled, "never parked, never failed")
        XCTAssertEqual(ended.failureKind, "speech-service-waiting")
        XCTAssertEqual(ended.serviceWaitCount, 0)
        let journal = try await store.preparationJournal(for: PodcastPreparationPipeline.requestID(for: try ItemID(rawValue: id)))
        XCTAssertFalse(journal.contains { $0.status.stage == .failed })
        XCTAssertTrue(journal.contains { $0.status.stage == .cancelled })
        XCTAssertTrue(try episode(id, model).preparationState.isPrepared, "the Ready audio stays playable")
        let ready = try await store.readyRevision(for: try ItemID(rawValue: id))
        XCTAssertNotNil(ready)
        XCTAssertEqual(model.prepareAgainRows[id]?.phase, .note("Prepare Again stopped: the speech service is down."))
        XCTAssertNil(model.preparationRetryTimers[probeSlot], "Prepare Again never arms the probe")
        XCTAssertFalse(model.deferredAutomaticPreparations.contains { $0.episodeID == id })
    }
}

/// A fake worker: the worker request fails with the speech-wait code while `workerDown`, and the
/// speech probe answers by `probeUp`.
private actor SpeechFakeRunner: PodcastPipelineRunning {
    var workerStarts: Int { workerRequests.count }
    private(set) var probes = 0
    private(set) var workerRequests: [CloudSpeechTestRequest] = []
    private var workerDown = true
    private var probeUp = false

    func set(probeUp: Bool, workerDown: Bool) {
        self.probeUp = probeUp
        self.workerDown = workerDown
    }

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        let payload = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        if payload?["operation"] as? String == "speech-probe" {
            probes += 1
            return try JSONSerialization.data(withJSONObject: [
                "ok": true, "operation": "speech-probe", "speech": probeUp ? "ok" : "unavailable",
            ])
        }
        let speech = CloudSpeechTestRequest(payload)
        workerRequests.append(speech)
        if workerDown && speech.cloudImageDigest == nil {
            throw PodcastPreparationError.workerFailed(
                code: PodcastPreparationError.speechServiceWaitingCode,
                message: "The speech service did not recover within 30 minutes")
        }
        return try speech.success()
    }
}
