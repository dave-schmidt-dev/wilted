import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// The cross-process Cloud job lock (`cloud-job.lock`): one Cloud job at a time
/// across the app and the after-Quit helper, a bounded wait, and a deferral
/// (the episode stays queued) when the wait runs out. Temporary directories and a
/// fake worker only; no gcloud and no network. `flock` conflicts between two open
/// file descriptions, so two acquisitions in one test process behave as two processes.
@MainActor
final class WiltedCloudJobLockTests: XCTestCase {
    private let digest = "sha256:" + String(repeating: "a", count: 64)

    func testLockFileSitsBesideTheSpendLockAndTheWaitIsBoundedAtTenSeconds() async throws {
        XCTAssertEqual(WiltedCloudJobLock.lockName, "cloud-job.lock")
        XCTAssertEqual(WiltedCloudJobLock.waitLimit, 10)
        let directory = wiltedTemporaryDirectory("cloud-job-lock-file")
        let lock = try await WiltedCloudJobLock.acquire(directory: directory)
        defer { lock.release() }
        _ = try await WiltedCloudSpendLedger(directory: directory).totals()

        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("cloud-job.lock").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(WiltedCloudSpendLedger.lockName).path))
        let attributes = try FileManager.default.attributesOfItem(
            atPath: directory.appendingPathComponent("cloud-job.lock").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testASecondCallerWaitsThenGivesUpAndTheFirstReleaseFreesIt() async throws {
        let directory = wiltedTemporaryDirectory("cloud-job-lock-busy")
        let first = try await WiltedCloudJobLock.acquire(directory: directory)
        XCTAssertTrue(first.isHeld)

        let started = ContinuousClock.now
        do {
            _ = try await WiltedCloudJobLock.acquire(directory: directory, waitLimit: 0.5)
            XCTFail("the lock is held, so a second caller must not get it")
        } catch let busy as WiltedCloudJobBusy {
            XCTAssertEqual(busy, WiltedCloudJobBusy())
        }
        let waited = ContinuousClock.now - started
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(450), "it waited for the limit")
        XCTAssertLessThan(waited, .seconds(3), "and no longer")

        first.release()
        first.release()
        XCTAssertFalse(first.isHeld)
        let second = try await WiltedCloudJobLock.acquire(directory: directory, waitLimit: 0.5)
        XCTAssertTrue(second.isHeld)
        second.release()
    }

    func testAWaiterTakesTheLockAsSoonAsTheHolderReleasesIt() async throws {
        let directory = wiltedTemporaryDirectory("cloud-job-lock-handoff")
        let first = try await WiltedCloudJobLock.acquire(directory: directory)
        let releaser = Task {
            try await Task.sleep(for: .milliseconds(300))
            first.release()
        }
        let started = ContinuousClock.now
        let second = try await WiltedCloudJobLock.acquire(directory: directory, waitLimit: 60)
        try await releaser.value
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(30), "it did not wait out its limit")
        XCTAssertTrue(second.isHeld)
        second.release()
    }

    func testAFreedLockReleasesItsDescriptor() async throws {
        let directory = wiltedTemporaryDirectory("cloud-job-lock-freed")
        var first: WiltedCloudJobLock? = try await WiltedCloudJobLock.acquire(directory: directory)
        XCTAssertNotNil(first)
        first = nil
        let second = try await WiltedCloudJobLock.acquire(directory: directory, waitLimit: 0.5)
        second.release()
    }

    func testACancelledWaiterStopsWaiting() async throws {
        let directory = wiltedTemporaryDirectory("cloud-job-lock-cancel")
        let holder = try await WiltedCloudJobLock.acquire(directory: directory)
        defer { holder.release() }
        let waiter = Task { try await WiltedCloudJobLock.acquire(directory: directory, waitLimit: 30) }
        try await Task.sleep(for: .milliseconds(200))
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("a cancelled waiter must not take the lock")
        } catch is CancellationError {}
    }

    // MARK: Model wiring

    private func makeModel(_ directory: URL) -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        return model
    }

    func testOnlyACloudSettingTakesTheLockAndABusyLockIsReported() async throws {
        let directory = wiltedTemporaryDirectory("cloud-job-lock-model")
        let model = makeModel(directory)
        let local = WiltedAutomationSettings.defaults
        let cloud = local.settingTranscriptionModel(.cloud)

        guard case .notNeeded = await model.takeCloudJobLock(settings: local, waitLimit: 0.2) else {
            return XCTFail("a local run takes no Cloud lock")
        }
        let outside = try await WiltedCloudJobLock.acquire(
            directory: model.libraryURL.deletingLastPathComponent())
        guard case .notNeeded = await model.takeCloudJobLock(settings: local, waitLimit: 0.2) else {
            return XCTFail("a local run is never blocked by a Cloud job")
        }
        guard case .busy = await model.takeCloudJobLock(settings: cloud, waitLimit: 0.2) else {
            return XCTFail("a Cloud run finds the lock busy")
        }
        outside.release()
        guard case let .held(lock) = await model.takeCloudJobLock(settings: cloud, waitLimit: 0.2) else {
            return XCTFail("a Cloud run takes the free lock")
        }
        lock.release()
    }

    func testACloudJobHeldElsewhereLeavesTheEpisodeQueuedAndItRunsOnceTheLockIsFree() async throws {
        let directory = wiltedTemporaryDirectory("cloud-job-lock-run")
        let feedURL = try XCTUnwrap(URL(string: "https://example.test/job-lock.xml"))
        let enclosure = try XCTUnwrap(URL(string: "https://example.test/job-lock.mp3"))
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let itemID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "job-lock", enclosureURL: enclosure)
        let runner = StartRecordingRunner()
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Cloud", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                    itemID, guid: "job-lock", feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                    publishedAt: created.date, directory: directory, store: store, created: created)
                return store
            },
            podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.automationSettings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .manual,
            transcriptPolicy: .noLocalSTT, removeAds: false)
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let policy = try cloudPolicy(model)
        await model.selectTranscriptionModel(.cloud)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == itemID.rawValue })

        // Another process (the after-Quit helper) is in the middle of a Cloud job.
        let outside = try await WiltedCloudJobLock.acquire(directory: directory)
        let started = ContinuousClock.now
        XCTAssertTrue(model.prepareEpisode(episode, policySnapshot: policy))
        try await eventually("the busy Cloud run to be queued again", seconds: 25) {
            model.preparationRetryTimers[episode.id] != nil
        }
        let waited = ContinuousClock.now - started
        XCTAssertGreaterThanOrEqual(waited, .seconds(9), "the run waited for the lock up to the limit")
        XCTAssertLessThan(waited, .seconds(20), "and never longer")
        let ran = await runner.started
        XCTAssertFalse(ran, "no Cloud work starts without the lock")
        let ledger = try await WiltedCloudSpendLedger(directory: directory).entries()
        XCTAssertTrue(ledger.isEmpty, "nothing was reserved")
        let ticket = try await model.store?.workTicket(kind: .podcastPreparation, subjectID: episode.id)
        XCTAssertTrue([.pending, .deferred].contains(try XCTUnwrap(ticket).state), "the episode stays queued")
        XCTAssertTrue(model.deferredAutomaticPreparations.contains { $0.episodeID == episode.id })

        outside.release()
        await model.startDeferredPreparationsForCloud()
        try await eventually("the queued run to start once the lock is free", seconds: 20) { await runner.started }
    }

    // MARK: Fixtures

    private func cloudPolicy(_ model: WiltedMacModel) throws -> PodcastPreparationPolicySnapshot {
        let directory = model.cloudTranscriptionConfigURL.deletingLastPathComponent()
        let object: [String: Any] = [
            "version": 1, "project": "wilted-test-proj", "region": "us-central1", "bucket": "wilted-test-bucket",
            "repository": "wilted-transcription", "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com",
            "imageDigest": digest,
        ]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: model.cloudTranscriptionConfigURL.path,
            contents: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            attributes: [.posixPermissions: 0o600]))
        let config = try XCTUnwrap(PodcastCloudTranscriptionConfig.load(from: model.cloudTranscriptionConfigURL))
        return PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud, cloudTranscription: config, removeAds: true)
    }

    private actor StartRecordingRunner: PodcastPipelineRunning {
        private(set) var started = false

        func run(
            request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
        ) async throws -> Data {
            started = true
            do { try await Task.sleep(for: .seconds(60)) } catch { throw CancellationError() }
            throw CancellationError()
        }
    }

    private func eventually(
        _ what: String, seconds: Double = 10, _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out waiting for \(what)")
    }
}
