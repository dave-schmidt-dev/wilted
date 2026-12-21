import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// The execution name a Cloud run reports as soon as it is submitted (`cloud.submitted`) reaches the
/// spend ledger before Quit finishes, so the next launch can cancel that named execution. Fake worker,
/// fake gcloud and temporary directories only.
@MainActor
final class WiltedCloudQuitNoteTests: XCTestCase {
    private let digest = "sha256:" + String(repeating: "a", count: 64)
    private let requestID = "123e4567-e89b-42d3-a456-426614174000"
    private let executionName = "wilted-transcription-abc12"

    private func writeConfig(_ directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let object: [String: Any] = [
            "version": 1, "project": "wilted-test-proj", "region": "us-central1", "bucket": "wilted-test-bucket",
            "repository": "wilted-transcription", "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com",
            "imageDigest": digest,
        ]
        let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]))
        return url
    }

    /// Emits `cloud.run` then `cloud.submitted` like the worker does, then waits until cancelled.
    private actor SubmittingCloudRunner: PodcastPipelineRunning {
        let executionName: String
        let requestID: UUID
        private(set) var started = false
        init(executionName: String, requestID: UUID) { self.executionName = executionName; self.requestID = requestID }

        func run(
            request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
        ) async throws -> Data {
            started = true
            onProgress(PodcastPreparationProgress(stage: "cloud.run", detail: "starting job", fraction: 0))
            onProgress(PodcastPreparationProgress(
                stage: "cloud.submitted", detail: "job submitted", requestID: requestID, executionName: executionName))
            do { try await Task.sleep(for: .seconds(60)) } catch { throw CancellationError() }
            throw CancellationError()
        }
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func ledgerEntry(_ model: WiltedMacModel) async throws -> WiltedCloudSpendEntry? {
        try await WiltedCloudSpendLedger(directory: model.cloudTranscriptionConfigURL.deletingLastPathComponent())
            .entries().first
    }

    private func cloudPolicy(_ model: WiltedMacModel) throws -> PodcastPreparationPolicySnapshot {
        let configURL = try writeConfig(model.cloudTranscriptionConfigURL.deletingLastPathComponent())
        let config = try XCTUnwrap(PodcastCloudTranscriptionConfig.load(from: configURL))
        return PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud, cloudTranscription: config, removeAds: true)
    }

    func testQuitOneSecondAfterSubmissionLeavesANamedExecutionTheNextLaunchCancels() async throws {
        let directory = wiltedTemporaryDirectory("quit-note")
        let feedURL = try XCTUnwrap(URL(string: "https://example.test/quit-note.xml"))
        let enclosure = try XCTUnwrap(URL(string: "https://example.test/quit-note.mp3"))
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let itemID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "quit-note", enclosureURL: enclosure)
        let runner = SubmittingCloudRunner(executionName: executionName, requestID: try XCTUnwrap(UUID(uuidString: requestID)))
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Cloud", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                    itemID, guid: "quit-note", feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                    publishedAt: created.date, directory: directory, store: store, created: created)
                return store
            },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        addTeardownBlock { SubprocessPodcastPipelineRunner.setAppTerminating(false) }
        model.automationSettings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .manual,
            transcriptPolicy: .noLocalSTT, removeAds: false)
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let policy = try cloudPolicy(model)
        await model.selectTranscriptionModel(.cloud)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == itemID.rawValue })

        XCTAssertTrue(model.prepareEpisode(episode, policySnapshot: policy))
        try await eventually("the fake worker to submit its job") { await runner.started }
        try await Task.sleep(for: .seconds(1))
        let started = ContinuousClock.now
        try await model.drainLocalWorkForTermination()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertEqual(model.cloudNoteWrites.pendingCount, 0, "Quit waited for the note writes")

        let noted = try await ledgerEntry(model)
        let entry = try XCTUnwrap(noted)
        XCTAssertEqual(entry.executionName, executionName, "recorded from the structured field, before any poll")
        XCTAssertEqual(entry.requestID, requestID)
        XCTAssertNotNil(entry.jobStartedAt)
        XCTAssertNil(entry.settledUSD, "no report came: the worst case stays reserved")

        // The next launch reads the ledger and cancels exactly that execution.
        let describe = #"{"metadata":{"name":"\#(executionName)"},"status":{"startTime":"2026-12-21T10:00:00.000000Z","conditions":[{"type":"Completed","status":"Unknown"}]},"spec":{"template":{"spec":{"containers":[{"args":["\#(requestID)","sha","1","2.0"]}]}}}}"#
        let calls = LockedCalls()
        let runnerFake: WiltedGcloudRunner = { arguments, _ in
            calls.append(arguments)
            return arguments.starts(with: ["run", "jobs", "executions", "describe"]) ? .ok(describe) : .ok()
        }
        let directoryOfLedger = model.cloudTranscriptionConfigURL.deletingLastPathComponent()
        let moment = Date().addingTimeInterval(600)
        let outcome = await WiltedCloudReconciler(
            directory: directoryOfLedger, configURL: model.cloudTranscriptionConfigURL, runner: runnerFake,
            reservedBefore: moment, liveEpisodeIDs: [], now: { moment }).reconcile()
        XCTAssertEqual(outcome.cancelled, 1)
        XCTAssertTrue(calls.values.contains { $0.starts(with: ["run", "jobs", "executions", "cancel", executionName]) })
    }

    func testAPrepareAgainCloudRunRecordsTheExecutionNameToo() async throws {
        let directory = wiltedTemporaryDirectory("prepare-again-note")
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let episodeID = try await installPreparedLarderEpisode(into: store, directory: directory, suffix: "cloud-note")
        let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/larder-admission-cloud-note.mp3"))
        let body = Data("a different original".utf8)
        let runner = SubmittingCloudRunner(executionName: executionName, requestID: try XCTUnwrap(UUID(uuidString: requestID)))
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, storeBootstrap: { _ in store },
            podcastDownloadTransportFactory: {
                StubPodcastDownloadTransport(events: [
                    .response(.init(url: enclosure, statusCode: 200, mediaType: "audio/mpeg",
                                    expectedByteCount: Int64(body.count))),
                    .data(body),
                ])
            },
            podcastMediaValidatorFactory: { StubPodcastMediaValidator(duration: 12) },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.prepareAgainRetrySleep = { _ in }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let policy = try cloudPolicy(model)
        await model.selectTranscriptionModel(.cloud)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == episodeID.rawValue })
        let candidate = try XCTUnwrap(model.prepareAgainCandidates[episode.id])
        XCTAssertTrue(candidate.isCut)

        XCTAssertTrue(model.prepareEpisode(episode, policySnapshot: policy, again: candidate, keepsReady: true))
        try await eventually("the Prepare Again worker to submit its job") { await runner.started }
        try await eventually("the execution name to reach the ledger") {
            (try? await self.ledgerEntry(model))?.executionName == self.executionName
        }
        let entry = try await ledgerEntry(model)
        XCTAssertEqual(entry?.requestID, requestID)
        XCTAssertNil(entry?.settledUSD)
        XCTAssertTrue(model.cloudPreparationEpisodes.contains(episode.id))
    }
}

private final class LockedCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[String]] = []
    var values: [[String]] { lock.withLock { storage } }
    func append(_ call: [String]) { lock.withLock { storage.append(call) } }
}
