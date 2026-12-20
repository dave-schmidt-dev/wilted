import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Queued work picks up the Transcription setting when it starts running.
/// A job queued under one model runs under the setting in force at its start,
/// in the app and after Quit; the stored ticket keeps its bytes; Cloud with no
/// config fails closed; and Quit either cancels a registered Cloud run or
/// refuses one before any spend. Fake runners and temporary directories only.
@MainActor
final class WiltedTranscriptionRunStartTests: XCTestCase {
    private let digest = "sha256:" + String(repeating: "c", count: 64)
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))

    private var cohereQueued: PodcastPreparationPolicySnapshot {
        PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cohere2BQ4,
            removeAds: true, evenOutVoiceLoudness: true)
    }

    // MARK: Resolution

    func testRunPolicyTakesTheCurrentSettingAndRefusesCloudWithoutConfig() throws {
        let directory = wiltedTemporaryDirectory("run-start-resolve")
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        let cloud = WiltedAutomationSettings.defaults.settingTranscriptionModel(.cloud)

        XCTAssertThrowsError(try model.runPolicy(resolving: cohereQueued, settings: cloud)) { error in
            XCTAssertEqual(error as? WiltedCloudNotSetUp, WiltedCloudNotSetUp())
            XCTAssertEqual(error.localizedDescription, "Google Cloud is selected but not set up")
            XCTAssertEqual(WiltedMacModel.preparationFailureCause(for: error), "Google Cloud is selected but not set up")
            XCTAssertEqual(WiltedMacModel.windowFailureReason(for: error), "Google Cloud is selected but not set up")
        }

        try writeConfig(for: model)
        let config = try XCTUnwrap(model.cloudTranscriptionConfiguration)
        let resolved = try model.runPolicy(resolving: cohereQueued, settings: cloud)
        XCTAssertEqual(resolved.transcriptionModel, .cloud)
        XCTAssertEqual(resolved.transcriptionModelRevision, config.imageDigest)
        XCTAssertEqual(resolved.cloudTranscription, config)
        XCTAssertTrue(resolved.removeAds)
        XCTAssertTrue(resolved.evenOutVoiceLoudness)

        let local = try model.runPolicy(resolving: resolved, settings: .defaults)
        XCTAssertEqual(local.transcriptionModel, .parakeet)
        XCTAssertNil(local.cloudTranscription)
        XCTAssertNil(local.transcriptionModelRevision)

        let unknown = try unknownModelSnapshot()
        XCTAssertEqual(try model.runPolicy(resolving: unknown, settings: cloud), unknown)
    }

    // MARK: Foreground

    /// A Cohere-queued off-peak job runs on Google Cloud when Cloud is selected
    /// at its start: it passes Cloud spend admission, is registered for the Quit
    /// sweep while running, and its stored ticket bytes are not rewritten.
    func testForegroundOffPeakRunOfACohereQueuedJobUsesCloudWhenCloudIsSelected() async throws {
        let runner = RunStartRecordingRunner(waits: true)
        let fixture = try await makeForeground("run-start-offpeak", runner: runner)
        let model = fixture.model
        try writeConfig(for: model)
        let now = try XCTUnwrap(Calendar.current.date(
            from: DateComponents(year: 2026, month: 12, day: 13, hour: 12, minute: 30)))
        let window = offPeakWindow()
        model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: window,
            transcriptPolicy: .bestAvailable, removeAds: true
        ).settingTranscriptionModel(.cloud))
        let policyData = try JSONEncoder().encode(cohereQueued)
        try await fixture.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID,
            policySnapshot: policyData, processingPolicy: try JSONEncoder().encode(window),
            requestedAt: Timestamp(now), requestSequence: 1)

        try await model.runOffPeakOpening(now, session: nil, now: { now })
        await runner.waitForStart()
        let invocations = await runner.invocations
        XCTAssertGreaterThan(invocations, 0, "the off-peak run reached the worker")
        let sawCloud = await runner.sawCloudRequest
        XCTAssertTrue(sawCloud, "the worker request is a Cloud request")
        let ledgerAtStart = await runner.ledgerEntriesAtFirstCall
        XCTAssertEqual(ledgerAtStart, [fixture.episodeID], "Cloud spend admission reserved before the worker ran")
        XCTAssertTrue(model.cloudPreparationEpisodes.contains(fixture.episodeID), "registered while running")
        let ticket = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: fixture.episodeID)
        XCTAssertEqual(ticket?.state, .running)
        XCTAssertEqual(ticket?.policySnapshot, policyData, "the stored ticket policy bytes are unchanged")

        model.podcastPreparationTasks[fixture.episodeID]?.cancel()
        await model.waitForPodcastPreparationOperationsForTesting()
        XCTAssertFalse(model.cloudPreparationEpisodes.contains(fixture.episodeID))
    }

    /// Cloud selected with its config missing: the run fails closed with the
    /// plain reason, never transcribes locally and reserves nothing.
    func testForegroundRunWithCloudSelectedAndNoConfigFailsClosed() async throws {
        let runner = RunStartRecordingRunner(waits: false)
        let fixture = try await makeForeground("run-start-missing", runner: runner)
        let model = fixture.model
        model.updateAutomationSettings { $0.settingTranscriptionModel(.cloud) }
        XCTAssertNil(model.cloudTranscriptionConfiguration)

        XCTAssertTrue(model.prepareEpisode(fixture.episode, policySnapshot: cohereQueued))
        await model.waitForPodcastPreparationOperationsForTesting()

        let invocations = await runner.invocations
        XCTAssertEqual(invocations, 0, "no local transcription ran")
        XCTAssertEqual(model.preparationFailureCauses[fixture.episodeID], "Google Cloud is selected but not set up")
        XCTAssertFalse(model.cloudPreparationEpisodes.contains(fixture.episodeID))
        let ticket = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: fixture.episodeID)
        XCTAssertEqual(ticket?.state, .failed)
        // Compared as values: a fresh encode need not repeat the stored key order.
        let stored = try ticket?.policySnapshot.map {
            try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: $0)
        }
        XCTAssertEqual(stored, cohereQueued, "the queued policy was not rewritten")
        let ledger = try await WiltedCloudSpendLedger(directory: ledgerDirectory(model)).entries()
        XCTAssertTrue(ledger.isEmpty, "no reservation was written")
    }

    /// A snapshot naming a model this build does not know is not resolved: it
    /// fails before any worker call even with Cloud selected.
    func testUnrecognizedModelSnapshotIsNotResolvedAndFailsBeforeTheWorker() async throws {
        let runner = RunStartRecordingRunner(waits: false)
        let fixture = try await makeForeground("run-start-unknown", runner: runner)
        let model = fixture.model
        try writeConfig(for: model)
        await model.selectTranscriptionModel(.cloud)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cloud)

        XCTAssertTrue(model.prepareEpisode(fixture.episode, policySnapshot: try unknownModelSnapshot()))
        await model.waitForPodcastPreparationOperationsForTesting()

        let invocations = await runner.invocations
        XCTAssertEqual(invocations, 0, "the worker was never called")
        let ticket = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: fixture.episodeID)
        XCTAssertEqual(ticket?.state, .failed)
        let ledger = try await WiltedCloudSpendLedger(directory: ledgerDirectory(model)).entries()
        XCTAssertTrue(ledger.isEmpty, "no Cloud spend was admitted")
    }

    // MARK: Quit

    /// Quit begins before a Cloud-resolved run reaches admission: admission
    /// refuses and writes no reservation.
    func testQuitBeforeAdmissionRefusesWithNoReservation() async throws {
        let runner = RunStartRecordingRunner(waits: false)
        let fixture = try await makeForeground("run-start-quit-refuse", runner: runner)
        let model = fixture.model
        try writeConfig(for: model)
        let config = try XCTUnwrap(model.cloudTranscriptionConfiguration)
        let policy = cohereQueued.resolvedForRun(
            transcriptionModel: .cloud, precision: .sixteenBit, cloudTranscription: config)
        addTeardownBlock { @MainActor in model.resumeAdmittingWorkAfterCancelledTermination() }

        model.stopAdmittingWorkForTermination()
        XCTAssertTrue(model.isQuitInProgress)
        do {
            _ = try await model.admitCloudSpend(policy: policy, episode: fixture.episode, opening: nil)
            XCTFail("admission must refuse once Quit has begun")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected refusal \(error)")
        }
        let ledger = try await WiltedCloudSpendLedger(directory: ledgerDirectory(model)).entries()
        XCTAssertTrue(ledger.isEmpty, "no reservation was written")
        let local = try await model.admitCloudSpend(policy: cohereQueued, episode: fixture.episode, opening: nil)
        XCTAssertNil(local, "a local policy is untouched by Quit")
    }

    /// A Cloud-resolved run registered before Quit is in the set the Quit
    /// sweep cancels, and Quit does not wait for it.
    func testCloudRunRegisteredBeforeQuitIsCancelledByTheQuitSweep() async throws {
        let runner = RunStartRecordingRunner(waits: true)
        let fixture = try await makeForeground("run-start-quit-sweep", runner: runner)
        let model = fixture.model
        addTeardownBlock { SubprocessPodcastPipelineRunner.setAppTerminating(false) }
        try writeConfig(for: model)
        await model.selectTranscriptionModel(.cloud)

        XCTAssertTrue(model.prepareEpisode(fixture.episode, policySnapshot: cohereQueued))
        XCTAssertFalse(model.cloudPreparationEpisodes.contains(fixture.episodeID), "nothing is registered at queue time")
        await runner.waitForStart()
        XCTAssertTrue(model.cloudPreparationEpisodes.contains(fixture.episodeID))
        XCTAssertFalse(model.isProcessingForTermination, "a Cloud run never holds Quit")

        try await model.drainLocalWorkForTermination()
        XCTAssertNil(model.podcastPreparationTasks[fixture.episodeID], "the Quit sweep cancelled the run")
        XCTAssertTrue(model.cloudPreparationEpisodes.isEmpty)
        let cancelled = await runner.cancelled
        XCTAssertTrue(cancelled)
    }

    // MARK: After Quit

    /// The after-Quit helper resolves a Cohere-queued job to Cloud from the
    /// setting it loads, passes Cloud spend admission before the worker, and
    /// leaves the stored ticket bytes unchanged.
    func testAfterQuitRunOfACohereQueuedJobUsesCloudWhenCloudIsSelected() async throws {
        let fixture = try await makeBackground("run-start-after-quit", cloudConfig: true)
        try await fixture.model.runBackgroundPreparation(
            fixture.candidate, pipeline: try XCTUnwrap(fixture.model.podcastPreparationPipeline),
            store: fixture.store, session: fixture.session, now: { [now = fixture.now] in now })

        let sawCloud = await fixture.runner.sawCloudRequest
        XCTAssertTrue(sawCloud, "the worker request is a Cloud request")
        let ledgerAtStart = await fixture.runner.ledgerEntriesAtFirstCall
        XCTAssertEqual(ledgerAtStart, [fixture.episodeID], "Cloud spend admission reserved before the worker ran")
        let ticket = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: fixture.episodeID)
        XCTAssertEqual(ticket?.policySnapshot, fixture.policyData, "the stored ticket policy bytes are unchanged")
    }

    func testAfterQuitRunWithCloudSelectedAndNoConfigFailsClosed() async throws {
        let fixture = try await makeBackground("run-start-after-quit-missing", cloudConfig: false)
        try await fixture.model.runBackgroundPreparation(
            fixture.candidate, pipeline: try XCTUnwrap(fixture.model.podcastPreparationPipeline),
            store: fixture.store, session: fixture.session, now: { [now = fixture.now] in now })

        let invocations = await fixture.runner.invocations
        XCTAssertEqual(invocations, 0, "no local transcription ran")
        let record = try WiltedWindowLedger(directory: ledgerDirectory(fixture.model)).current(opening: fixture.now)
        let episode = record?.episodes.first { $0.itemID == fixture.episodeID }
        XCTAssertEqual(episode?.outcome, .failed)
        XCTAssertEqual(episode?.failureReason, "Google Cloud is selected but not set up")
        let ledger = try await WiltedCloudSpendLedger(directory: ledgerDirectory(fixture.model)).entries()
        XCTAssertTrue(ledger.isEmpty, "no reservation was written")
        let ticket = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: fixture.episodeID)
        XCTAssertEqual(ticket?.policySnapshot, fixture.policyData)
    }

    // MARK: Fixtures

    private struct Foreground {
        let model: WiltedMacModel
        let store: LocalLibraryStore
        let episode: WiltedMacEpisode
        var episodeID: String { episode.id }
    }

    private struct Background {
        let model: WiltedMacModel
        let store: LocalLibraryStore
        let candidate: WiltedBackgroundPreparationCandidate
        let session: WiltedBackgroundSession
        let runner: RunStartRecordingRunner
        let policyData: Data
        let now: Date
        var episodeID: String { candidate.episode.id }
    }

    private func ledgerDirectory(_ model: WiltedMacModel) -> URL { model.libraryURL.deletingLastPathComponent() }

    private func offPeakWindow() -> WiltedAutomationProcessingPolicy {
        .offPeak(WiltedAutomationOffPeakWindow(
            start: WiltedAutomationLocalTime(hour: 12, minute: 30)!,
            end: WiltedAutomationLocalTime(hour: 23, minute: 59)!)!)
    }

    private func unknownModelSnapshot() throws -> PodcastPreparationPolicySnapshot {
        try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"future-model","removeAds":true}"#.utf8))
    }

    private func writeConfig(for model: WiltedMacModel) throws {
        let url = model.cloudTranscriptionConfigURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let object: [String: Any] = [
            "version": 1, "project": "wilted-test-proj", "region": "us-central1", "bucket": "wilted-test-bucket",
            "repository": "wilted-transcription", "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com",
            "imageDigest": digest,
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertTrue(FileManager.default.createFile(
            atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]))
    }

    private func makeForeground(_ name: String, runner: RunStartRecordingRunner) async throws -> Foreground {
        let directory = wiltedTemporaryDirectory(name)
        let feedURL = try XCTUnwrap(URL(string: "https://example.test/\(name).xml"))
        let enclosure = try XCTUnwrap(URL(string: "https://example.test/\(name).mp3"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let itemID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: name, enclosureURL: enclosure)
        let created = created
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Run start", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                    itemID, guid: name, feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                    publishedAt: created.date, directory: directory, store: store, created: created)
                return store
            },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        await runner.setLedgerDirectory(model.libraryURL.deletingLastPathComponent())
        model.automationSettings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .manual,
            transcriptPolicy: .bestAvailable, removeAds: true)
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let store = try XCTUnwrap(model.store)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == itemID.rawValue })
        return Foreground(model: model, store: store, episode: episode)
    }

    private func makeBackground(_ name: String, cloudConfig: Bool) async throws -> Background {
        let directory = wiltedTemporaryDirectory(name)
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let now = try XCTUnwrap(Calendar.current.date(
            from: DateComponents(year: 2026, month: 12, day: 13, hour: 12, minute: 30)))
        let preferences = WiltedMacTestPreferences.ephemeral()
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/\(name).xml"))
        let enclosureURL = try XCTUnwrap(URL(string: "https://media.example.test/\(name).mp3"))
        let guid = "\(name)-\(UUID().uuidString)"
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let runner = RunStartRecordingRunner(waits: false)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            podcastPipelineRunnerFactory: { runner },
            preferences: preferences, backgroundExecution: true)
        addTeardownBlock { await model.close() }
        await runner.setLedgerDirectory(model.libraryURL.deletingLastPathComponent())
        if cloudConfig { try writeConfig(for: model) }
        let window = offPeakWindow()
        // The helper reads the setting from its preferences; Cloud is selected there.
        model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: window,
            transcriptPolicy: .bestAvailable, removeAds: true
        ).settingTranscriptionModel(.cloud))
        XCTAssertEqual(WiltedMacModel.loadAutomationSettings(from: preferences).transcriptionModel, .cloud)

        let episodeID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosureURL)
        let timestamp = Timestamp(now)
        try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Run start", createdAt: timestamp))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: timestamp))
        try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
            episodeID: episodeID, guid: guid, feedID: feedID, feedURL: feedURL, enclosureURL: enclosureURL,
            directory: directory, store: store, created: timestamp)
        model.store = store
        model.configurePreparationPipeline(store, background: true)
        let policyData = try JSONEncoder().encode(cohereQueued)
        try await store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: episodeID.rawValue,
            policySnapshot: policyData, processingPolicy: try JSONEncoder().encode(window),
            requestedAt: timestamp, requestSequence: 1)

        guard case let .offPeak(offPeak) = window else { throw XCTSkip("unreachable") }
        let admitting = WiltedBackgroundSession(directory: directory, enabled: { true })
        let candidates = try await model.savedOffPeakPreparationCandidates(
            in: store, opening: now, window: offPeak, session: admitting, now: now, members: nil)
        let candidate = try XCTUnwrap(candidates.first, "the fixture admits one candidate")
        XCTAssertEqual(candidate.policy.transcriptionModel, .cohere2BQ4, "queued under Cohere")
        return Background(
            model: model, store: store, candidate: candidate,
            session: WiltedBackgroundSession(directory: directory, enabled: { true }),
            runner: runner, policyData: policyData, now: now)
    }
}

/// Records what each worker request asked for and which Cloud reservations
/// existed when the worker was first called. Waits like a Cloud worker polling
/// an execution until cancelled, or answers a plain failure at once.
private actor RunStartRecordingRunner: PodcastPipelineRunning {
    private let waits: Bool
    private var ledgerDirectory: URL?
    private(set) var invocations = 0
    private(set) var sawCloudRequest = false
    private(set) var ledgerEntriesAtFirstCall: [String]?
    private(set) var cancelled = false
    private var started = false

    init(waits: Bool) { self.waits = waits }

    func setLedgerDirectory(_ url: URL) { ledgerDirectory = url }

    func waitForStart() async {
        for _ in 0..<1_000 where !started { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func run(
        request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        invocations += 1
        let fields = (try? JSONSerialization.jsonObject(with: request) as? [String: Any]) ?? [:]
        if fields["cloudTranscript"] != nil { sawCloudRequest = true }
        if ledgerEntriesAtFirstCall == nil, let ledgerDirectory {
            let entries = (try? await WiltedCloudSpendLedger(directory: ledgerDirectory).entries()) ?? []
            ledgerEntriesAtFirstCall = entries.map(\.episodeID)
        }
        started = true
        guard waits else {
            return try JSONSerialization.data(withJSONObject: [
                "ok": false, "code": "fixture-stop", "message": "fixture stop",
            ] as [String: Any])
        }
        onProgress(PodcastPreparationProgress(
            stage: "cloud.run", detail: "wilted-transcription-abc12 running for 5s", fraction: 0.1))
        do { try await Task.sleep(for: .seconds(60)) } catch {
            cancelled = true
            throw CancellationError()
        }
        throw CancellationError()
    }
}
