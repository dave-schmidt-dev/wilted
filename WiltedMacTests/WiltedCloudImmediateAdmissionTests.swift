import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Google Cloud has no off-peak window: automatic preparation under Off-peak runs at
/// once, switching to Cloud starts what already waits, and spend admission gets no
/// window. Synthetic stores and a fake worker only.
@MainActor
final class WiltedCloudImmediateAdmissionTests: XCTestCase {
    private let digest = "sha256:" + String(repeating: "a", count: 64)
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))

    private func writeCloudConfig(in directory: URL) throws {
        let document: [String: Any] = [
            "version": 1, "project": "wilted-test-project", "region": "us-central1",
            "bucket": "wilted-transcription-wilted-test-project", "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-project.iam.gserviceaccount.com",
            "imageDigest": digest,
        ]
        let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func offPeak() throws -> WiltedAutomationProcessingPolicy {
        let start = try XCTUnwrap(WiltedAutomationLocalTime(hour: 22, minute: 30))
        let end = try XCTUnwrap(WiltedAutomationLocalTime(hour: 6, minute: 15))
        return .offPeak(try XCTUnwrap(WiltedAutomationOffPeakWindow(start: start, end: end)))
    }

    private func settings(_ processing: WiltedAutomationProcessingPolicy) -> WiltedAutomationSettings {
        WiltedAutomationSettings(refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: processing,
                                 transcriptPolicy: .noLocalSTT, removeAds: false)
    }

    private var noon: Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12)) ?? Date()
    }

    // MARK: Fixture-mode model (no store)

    private func fixture(_ suffix: String) throws -> (WiltedMacModel, [WiltedMacEpisode]) {
        let directory = wiltedTemporaryDirectory(suffix)
        try writeCloudConfig(in: directory)
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"],
            stateDirectoryOverride: directory, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        return (model, Array(model.episodes.prefix(2)))
    }

    private func isRunning(_ model: WiltedMacModel, _ id: String) -> Bool {
        model.episodes.first { $0.id == id }?.preparationState.isRunning == true
    }

    func testEffectiveProcessingOnlyChangesOffPeakUnderCloud() throws {
        let window = try offPeak()
        typealias Model = WiltedMacModel
        XCTAssertEqual(Model.effectiveAutomaticProcessing(policy: window, transcription: .cloud), .immediate)
        XCTAssertEqual(Model.effectiveAutomaticProcessing(policy: window, transcription: .parakeet), window)
        XCTAssertEqual(Model.effectiveAutomaticProcessing(policy: window, transcription: .cohere2BQ4), window)
        XCTAssertEqual(Model.effectiveAutomaticProcessing(policy: .manual, transcription: .cloud), .manual)
        XCTAssertEqual(Model.effectiveAutomaticProcessing(policy: .immediate, transcription: .cloud), .immediate)
    }

    func testCloudWithOffPeakStartsANewDownloadAtOnce() async throws {
        let (model, episodes) = try fixture("cloud-immediate-new")
        let episode = try XCTUnwrap(episodes.first)
        await model.selectTranscriptionModel(.cloud)
        model.setAutomationSettings(settings(try offPeak()).settingTranscriptionModel(.cloud))

        model.admitAutomaticPreparation(for: episode, at: noon)

        XCTAssertTrue(isRunning(model, episode.id))
        XCTAssertFalse(model.isDeferredForOffPeak(episode.id))
        XCTAssertTrue(model.deferredAutomaticPreparations.isEmpty)
        XCTAssertTrue(model.preparationQueue.isEmpty)
        await model.waitForPodcastPreparationOperationsForTesting()
    }

    func testSwitchingToCloudStartsDeferredJobsAndBackToThisMacDefersTheNextDownload() async throws {
        let (model, episodes) = try fixture("cloud-immediate-switch")
        let first = try XCTUnwrap(episodes.first)
        let second = WiltedMacEpisode(
            id: "cloud-immediate-second", title: "Second episode", feedTitle: first.feedTitle, summary: "",
            artworkURL: nil, releasedAt: first.releasedAt, publishedAt: nil, sourceDurationSeconds: 60,
            durationSeconds: 60, playbackSeconds: 0, downloadState: .completed)
        model.episodes.append(second)
        model.setAutomationSettings(settings(try offPeak()).settingTranscriptionModel(.parakeet))
        model.admitAutomaticPreparation(for: first, at: noon)
        XCTAssertTrue(model.isDeferredForOffPeak(first.id))
        XCTAssertFalse(Self.persistedDeferrals(model).isEmpty)

        await model.selectTranscriptionModel(.cloud)

        XCTAssertFalse(model.isDeferredForOffPeak(first.id), "no off-peak waiting row is left")
        XCTAssertTrue(model.deferredAutomaticPreparations.isEmpty)
        XCTAssertTrue(Self.persistedDeferrals(model).isEmpty, "the saved record is gone too")
        XCTAssertTrue(isRunning(model, first.id))
        XCTAssertTrue(model.preparationQueue.isEmpty)
        await model.waitForPodcastPreparationOperationsForTesting()

        await model.selectTranscriptionModel(.parakeet)
        model.admitAutomaticPreparation(for: second, at: noon)
        XCTAssertTrue(model.isDeferredForOffPeak(second.id), "On this Mac defers new work again")
    }

    private static func persistedDeferrals(_ model: WiltedMacModel) -> [WiltedMacModel.DeferredAutomaticPreparation] {
        WiltedMacModel.loadDeferredAutomaticPreparations(from: model.preferences)
    }

    // MARK: Store-backed model with a fake worker

    private func storeModel(
        _ names: [String], runner: CloudFakeRunner
    ) async throws -> (WiltedMacModel, LocalLibraryStore, URL, [String: String]) {
        let directory = wiltedTemporaryDirectory("cloud-immediate-store")
        try writeCloudConfig(in: directory)
        let feedURL = URL(string: "https://example.test/cloud-immediate.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        var ids: [String: String] = [:]
        for name in names {
            ids[name] = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: name,
                enclosureURL: URL(string: "https://example.test/\(name).mp3")!).rawValue
        }
        let jobIDs = ids
        let created = created
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL,
                    title: "Cloud immediate", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                for name in names {
                    try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                        try ItemID(rawValue: jobIDs[name]!), guid: name, feedID: feedID, feedURL: feedURL,
                        enclosureURL: URL(string: "https://example.test/\(name).mp3")!, publishedAt: created.date,
                        directory: directory, store: store, created: created)
                }
                return store
            }, podcastDownloadTransportFactory: {
                FailingPodcastDownloadTransport(enclosureURL: URL(string: "https://example.test/x.mp3")!, statusCode: 404)
            }, podcastPipelineRunnerFactory: { runner }, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(settings(try offPeak()).settingTranscriptionModel(.parakeet))
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        model.stopAutomationTicker()
        return (model, try XCTUnwrap(model.store), directory, ids)
    }

    func testHeldDeferredEpisodeStaysDeferredWhenSwitchingToCloud() async throws {
        let runner = CloudFakeRunner()
        let (model, _, _, ids) = try await storeModel(["held", "free"], runner: runner)
        let held = try XCTUnwrap(model.episodes.first { $0.id == ids["held"] })
        let free = try XCTUnwrap(model.episodes.first { $0.id == ids["free"] })
        model.possibleDuplicateHeldIDs = []
        model.admitAutomaticPreparation(for: held, at: noon)
        model.admitAutomaticPreparation(for: free, at: noon)
        XCTAssertTrue(model.isDeferredForOffPeak(held.id))
        XCTAssertTrue(model.isDeferredForOffPeak(free.id))

        model.possibleDuplicateHeldIDs = [held.id]
        await model.selectTranscriptionModel(.cloud)

        XCTAssertTrue(model.isDeferredForOffPeak(held.id), "a held episode is never started automatically")
        XCTAssertFalse(model.isDeferredForOffPeak(free.id))
        XCTAssertNil(model.podcastPreparationTasks[held.id])
        await model.waitForPodcastPreparationOperationsForTesting()
    }

    func testCloudAdmissionReservesSpendWithNoWindow() async throws {
        let runner = CloudFakeRunner(blocking: true)
        let (model, _, directory, ids) = try await storeModel(["cloud"], runner: runner)
        await model.selectTranscriptionModel(.cloud)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == ids["cloud"] })

        model.admitAutomaticPreparation(for: episode, at: noon)

        XCTAssertTrue(model.deferredAutomaticPreparations.isEmpty, "no off-peak deferral at noon")
        let deadline = Date().addingTimeInterval(20)
        var entries: [WiltedCloudSpendEntry] = []
        while Date() < deadline, entries.isEmpty {
            entries = (try? await WiltedCloudSpendLedger(directory: directory).entries()) ?? []
            if entries.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        }
        let entry = try XCTUnwrap(entries.first, "the run reserved spend before the worker started")
        XCTAssertEqual(entry.episodeID, episode.id)
        XCTAssertNil(entry.windowOpening, "spend admission is given no window")
        await runner.release()
        await model.waitForPodcastPreparationOperationsForTesting()
    }

    func testCloudLimitTakeoverDeferredEpisodeStaysParkedWhenStartDeferredForCloudRuns() async throws {
        let runner = CloudFakeRunner()
        let (model, _, _, ids) = try await storeModel(["takeover"], runner: runner)
        let episode = try XCTUnwrap(model.episodes.first { $0.id == ids["takeover"] })
        let window = try offPeak()
        let flagged = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .noLocalSTT, removeAds: false, cloudLimitTakeover: true)
        model.deferredAutomaticPreparations = [
            WiltedMacModel.DeferredAutomaticPreparation(
                episodeID: episode.id, processingPolicy: window, policySnapshot: flagged,
                admittedAt: noon, requestSequence: 1)
        ]
        await model.selectTranscriptionModel(.cloud)
        await model.startDeferredPreparationsForCloud(at: noon)

        XCTAssertTrue(model.isDeferredForOffPeak(episode.id), "cloudLimitTakeover stays deferred for Off-peak")
        XCTAssertNil(model.podcastPreparationTasks[episode.id])
    }
}

/// Fake worker: answers every run, optionally holding the first until released.
private actor CloudFakeRunner: PodcastPipelineRunning {
    private let blocking: Bool
    private var released = false

    init(blocking: Bool = false) { self.blocking = blocking }

    func release() { released = true }

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        let payload = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        while blocking, !released { try await Task.sleep(for: .milliseconds(20)) }
        let audioPath = try XCTUnwrap(payload?["audioPath"] as? String)
        return try JSONSerialization.data(withJSONObject: [
            "ok": true, "protocolVersion": 2, "timing": "none",
            "audioPath": audioPath, "audioChanged": false,
            "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()] as [String: Any],
        ])
    }
}
