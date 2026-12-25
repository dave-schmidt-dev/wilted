import CryptoKit
import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

/// Keep, start, recovery and hand-over for the out-of-process Cloud prepare run.
@MainActor
final class WiltedCloudKeepTests: XCTestCase {
    let digest = "sha256:" + String(repeating: "a", count: 64)
    let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
    let feedURL = URL(string: "https://example.test/cloud-keep.xml")!
    let clock = PrepareTestClock()

    struct Spec: Sendable {
        let guid: String
        var duration: TimeInterval? = 60
        var downloaded = false
    }

    struct Rig {
        let model: WiltedMacModel
        let store: LocalLibraryStore
        let directory: URL
        let launcher: PrepareFakeLauncher
        let runner: CloudKeepRunner
        let feedID: ItemID
        let ids: [String: String]
        let downloadCounter: DownloadAttemptCounter?
    }

    func makeSettings(
        transcription: WiltedAutomationTranscriptionModel = .cloud,
        processing: WiltedAutomationProcessingPolicy = .immediate
    ) -> WiltedAutomationSettings {
        WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: processing,
            transcriptPolicy: .noLocalSTT, removeAds: false
        ).settingTranscriptionModel(transcription)
    }

    func writeCloudConfig(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let object: [String: Any] = [
            "version": 1, "project": "wilted-test-proj", "region": "us-central1",
            "bucket": "wilted-test-bucket", "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com",
            "imageDigest": digest,
        ]
        let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func makeRig(
        _ specs: [Spec],
        directory: URL? = nil,
        existing: Bool = false,
        settings: WiltedAutomationSettings? = nil,
        feedPolicy: FeedAutomationPolicy? = nil,
        runner: CloudKeepRunner? = nil,
        launcher: PrepareFakeLauncher? = nil,
        downloads: Bool = false,
        preferences: UserDefaults? = nil,
        seed: (@Sendable (LocalLibraryStore, [String: String]) async throws -> Void)? = nil
    ) async throws -> Rig {
        let dir = directory ?? wiltedTemporaryDirectory("cloud-keep")
        let runner = runner ?? CloudKeepRunner(digest: digest)
        try writeCloudConfig(in: dir)
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        var ids: [String: String] = [:]
        for spec in specs {
            ids[spec.guid] = try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: spec.guid,
                enclosureURL: URL(string: "https://example.test/\(spec.guid).mp3")!).rawValue
        }
        let jobIDs = ids, specsValue = specs
        let counter = downloads ? DownloadAttemptCounter() : nil
        let transport: (any PodcastDownloadTransporting)? = counter.map { counter in
            CountingPodcastDownloadTransport(counter: counter, events: [
                .response(.init(url: URL(string: "https://example.test/listen.mp3")!, statusCode: 200,
                                mediaType: "audio/mpeg", expectedByteCount: 4)),
                .data(Data("body".utf8)),
            ])
        }
        let transportFactory: WiltedMacPodcastDownloadTransportFactory?
        if let transport {
            transportFactory = { transport }
        } else {
            transportFactory = nil
        }
        let policy = feedPolicy ?? FeedAutomationPolicy(autoPrepare: .on)
        let createdValue = created
        let feedURLValue = feedURL
        let clockValue = clock
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: dir,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                if !existing {
                    try await store.save(feed: PodcastFeed(
                        itemID: feedID, canonicalURL: feedURLValue, title: "Cloud Keep", createdAt: createdValue))
                    try await store.save(subscription: PodcastSubscription(
                        feedID: feedID, subscribedAt: createdValue))
                    for spec in specsValue {
                        let itemID = try ItemID(rawValue: jobIDs[spec.guid]!)
                        if spec.downloaded {
                            try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                                itemID, guid: spec.guid, feedID: feedID, feedURL: feedURLValue,
                                enclosureURL: URL(string: "https://example.test/\(spec.guid).mp3")!,
                                publishedAt: createdValue.date, directory: dir, store: store, created: createdValue)
                        } else {
                            try await store.save(episode: try PodcastEpisode(
                                itemID: itemID, feedID: feedID, feedURL: feedURLValue, rssGUID: spec.guid,
                                title: "Episode \(spec.guid)", publishedTime: createdValue,
                                enclosureURL: URL(string: "https://example.test/\(spec.guid).mp3")!,
                                enclosureMediaType: "audio/mpeg", durationSeconds: spec.duration,
                                createdAt: createdValue))
                        }
                    }
                    try await store.save(feedAutomationPolicy: policy, for: feedID)
                }
                if let seed { try await seed(store, jobIDs) }
                return store
            },
            podcastDownloadTransportFactory: transportFactory,
            podcastMediaValidatorFactory: { StubPodcastMediaValidator(duration: 12) },
            podcastPipelineRunnerFactory: { runner },
            preferences: preferences ?? WiltedMacTestPreferences.ephemeral())
        let fake = launcher ?? PrepareFakeLauncher(root: dir, answers: PrepareTestLaunchAnswers { _, _ in
            startedAnswer("exec-keep")
        })
        model.cloudPrepareLauncherOverride = fake
        model.cloudPrepareNowOverride = { [clockValue] in clockValue.now }
        model.cloudPrepareAskWorkerOverride = { data in try await runner.handle(data) }
        model.setAutomationSettings(settings ?? self.makeSettings())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        model.stopAutomationTicker()
        return Rig(model: model, store: try XCTUnwrap(model.store), directory: dir,
                   launcher: fake, runner: runner, feedID: feedID, ids: ids, downloadCounter: counter)
    }

    func close(_ rig: Rig) async {
        await rig.model.cloudPrepareTrackerStorage?.stop()
        await rig.model.close()
    }

    func preparationTicket(_ rig: Rig, _ id: String) async throws -> WorkTicket? {
        try await rig.store.workTicket(kind: .podcastPreparation, subjectID: id)
    }

    func requirePreparationTicket(_ rig: Rig, _ id: String) async throws -> WorkTicket {
        let ticket = try await preparationTicket(rig, id)
        return try XCTUnwrap(ticket)
    }

    func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<800 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: Keep triggers

    func testMacIPhoneAndAutomaticKeepEachStartOneCloudRunAndNoDownload() async throws {
        for kind in ["mac", "phone", "automatic"] {
            let rig = try await makeRig([Spec(guid: "ep")], feedPolicy: FeedAutomationPolicy(
                autoKeep: .on, autoDownload: .off, autoPrepare: .on), downloads: true)
            addTeardownBlock { [model = rig.model] in
                await model.cloudPrepareTrackerStorage?.stop()
                await model.close()
            }
            let id = rig.ids["ep"]!
            let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
            switch kind {
            case "mac":
                let outcome = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
                XCTAssertTrue(outcome.accepted.contains(id))
                XCTAssertTrue(outcome.downloads.isEmpty)
            case "phone":
                let intent = try LibraryIntent.decideNewEpisode(
                    entryID: try ItemID(rawValue: id), decision: .keep, deviceID: "phone",
                    createdAt: clock.now, id: "phone-keep")
                let outcome = await rig.model.commitNewEpisodeIntent(intent, decidedAt: clock.now)
                XCTAssertEqual(outcome?.isApplied, true)
            default:
                let admitted = try await rig.model.admitAutomatically(
                    feedID: rig.feedID, feedEpisodes: rig.model.episodes,
                    newlySaved: [id], store: rig.store)
                XCTAssertEqual(admitted.downloads, [])
            }
            await rig.model.waitForCloudPreparationOperationsForTesting()
            let ticket = try await requirePreparationTicket(rig, id)
            XCTAssertEqual(ticket.state, .pending, kind)
            XCTAssertNotNil(ticket.cloudPreparationMark, kind)
            let downloadTicket = try await rig.store.workTicket(kind: .podcastDownload, subjectID: id)
            XCTAssertNil(downloadTicket, kind)
            XCTAssertEqual(rig.launcher.launchCount, 1, kind)
            let entries = try await WiltedCloudSpendLedger(directory: rig.directory).entries(now: clock.now)
                .filter(\.isPrepare)
            XCTAssertEqual(entries.count, 1, kind)
            XCTAssertEqual(entries.first?.requestID, ticket.cloudPreparationMark?.requestID, kind)
            XCTAssertEqual(rig.downloadCounter?.count, 0, kind)
            await self.close(rig)
        }
    }

    func testOffPeakPolicyStartsAutomaticCloudRunAtOnce() async throws {
        let window = try WiltedAutomationProcessingPolicy.offPeak(
            XCTUnwrap(WiltedAutomationOffPeakWindow(
                start: XCTUnwrap(WiltedAutomationLocalTime(hour: 22, minute: 0)),
                end: XCTUnwrap(WiltedAutomationLocalTime(hour: 6, minute: 0)))))
        let rig = try await makeRig(
            [Spec(guid: "ep")],
            settings: makeSettings(processing: window),
            feedPolicy: FeedAutomationPolicy(autoKeep: .on, autoDownload: .off, autoPrepare: .on))
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        _ = try await rig.model.admitAutomatically(
            feedID: rig.feedID, feedEpisodes: rig.model.episodes, newlySaved: [id], store: rig.store)
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertTrue(rig.model.deferredAutomaticPreparations.isEmpty)
        XCTAssertFalse(rig.model.isDeferredForOffPeak(id))
        XCTAssertEqual(rig.launcher.launchCount, 1)
    }

    func testShowWithAutoPrepareOffIsKeptAndNothingStarts() async throws {
        let rig = try await makeRig(
            [Spec(guid: "ep")],
            feedPolicy: FeedAutomationPolicy(autoDownload: .off, autoPrepare: .off), downloads: true)
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        let outcome = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        XCTAssertTrue(outcome.accepted.contains(id))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let preparation = try await preparationTicket(rig, id)
        let download = try await rig.store.workTicket(kind: .podcastDownload, subjectID: id)
        let decision = try await rig.store.episodeDecision(for: ItemID(rawValue: id))
        XCTAssertNil(preparation)
        XCTAssertNil(download)
        XCTAssertEqual(rig.launcher.launchCount, 0)
        XCTAssertEqual(decision?.decision, .keep)
        XCTAssertEqual(rig.downloadCounter?.count, 0)
    }

    func testQuitRightAfterEachKeepCommitsLaunchesOnce() async throws {
        let firstID = "11111111-2222-4333-8444-555555555555"
        let at = Timestamp(clock.now)
        for kind in ["mac", "phone", "automatic"] {
            let rig = try await makeRig([Spec(guid: "ep")], seed: { store, ids in
                let id = try ItemID(rawValue: ids["ep"]!)
                let data = try cloudKeepPolicyData(
                    in: store.mediaDirectory.deletingLastPathComponent(), requestID: firstID)
                switch kind {
                case "mac":
                    _ = try await store.admitEpisode(
                        EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .manual, decidedAt: at),
                        workTicketKinds: [], requestedAt: at, cloudPreparationSnapshot: data)
                case "phone":
                    _ = try await store.commitNewEpisodeIntent(
                        try LibraryIntent.decideNewEpisode(
                            entryID: id, decision: .keep, deviceID: "phone", createdAt: at.date, id: "phone-start"),
                        macCurrentlyProjectsNew: true, decidedAt: at.date, cloudPreparationSnapshot: data)
                default:
                    _ = try await store.admitEpisode(
                        EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .policy, decidedAt: at),
                        workTicketKinds: [], requestedAt: at, cloudPreparationSnapshot: data)
                }
            })
            addTeardownBlock { [model = rig.model] in
                await model.cloudPrepareTrackerStorage?.stop()
                await model.close()
            }
            let id = rig.ids["ep"]!
            await rig.model.waitForCloudPreparationOperationsForTesting()
            XCTAssertEqual(rig.launcher.launchCount, 1, kind)
            let ticket = try await requirePreparationTicket(rig, id)
            XCTAssertEqual(ticket.state, .pending, kind)
            XCTAssertEqual(ticket.attemptCount, 0, kind)
            let entries = try await WiltedCloudSpendLedger(directory: rig.directory).entries(now: clock.now)
                .filter(\.isPrepare)
            XCTAssertEqual(entries.count, 1, kind)
            await self.close(rig)
        }
    }

    // MARK: Hand-over

    func testRefusedOversizeAndUndecodableSourcesDownloadOnceAndUseUploadPath() async throws {
        for code in ["dns_failed", "response_too_large", "ffmpeg_decode_failed"] {
            let runner = CloudKeepRunner(digest: digest)
            let rig = try await makeRig([Spec(guid: "ep")], runner: runner, downloads: true)
            addTeardownBlock { [model = rig.model] in
                await model.cloudPrepareTrackerStorage?.stop()
                await model.close()
            }
            let id = rig.ids["ep"]!
            let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
            _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
            await rig.model.waitForCloudPreparationOperationsForTesting()
            await runner.setCheck(.failed(code))
            // The first poll may join one that read the earlier state, so the second is always fresh.
            await rig.model.cloudPrepareTrackerStorage?.poll()
            await rig.model.cloudPrepareTrackerStorage?.poll()
            await rig.model.waitForPodcastOperations()
            await rig.model.waitForPodcastPreparationOperationsForTesting()
            await rig.model.waitForCloudPreparationOperationsForTesting()
            XCTAssertEqual(rig.downloadCounter?.count, 1, code)
            let requests = await runner.leastRequests()
            let local = requests.filter { $0.object["operation"] == nil && $0.object["audioPath"] != nil }
            XCTAssertEqual(local.count, 1, code)
            XCTAssertNotNil(local.first?.object["cloudTranscript"], "\(code) uses the Cloud upload path")
            let ticket = try await requirePreparationTicket(rig, id)
            XCTAssertEqual(ticket.cloudPreparationMark, nil, code)
            await self.close(rig)
        }
    }

    func testSourceOverFourHoursPreparesOnThisMacAndNeverUploads() async throws {
        let runner = CloudKeepRunner(digest: digest)
        let rig = try await makeRig([Spec(guid: "ep", duration: 15_000)], runner: runner, downloads: true)
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        await rig.model.waitForPodcastOperations()
        await rig.model.waitForPodcastPreparationOperationsForTesting()
        XCTAssertEqual(rig.launcher.launchCount, 0)
        XCTAssertEqual(rig.downloadCounter?.count, 1)
        let entries = try await WiltedCloudSpendLedger(directory: rig.directory).entries(now: clock.now)
            .filter(\.isPrepare)
        XCTAssertTrue(entries.isEmpty, "over four hours never reserves or uploads to Google")
        let requests = await runner.leastRequests()
        let local = requests.filter { $0.object["operation"] == nil && $0.object["audioPath"] != nil }
        XCTAssertEqual(local.count, 1)
        XCTAssertNil(local.first?.object["cloudTranscript"])
        let ticket = try await requirePreparationTicket(rig, id)
        let snapshot = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: try XCTUnwrap(ticket.policySnapshot))
        XCTAssertNotEqual(snapshot.transcriptionModel, .cloud)
        XCTAssertEqual(snapshot.cloudLimitTakeover, true)
        XCTAssertNil(snapshot.cloudRequest)
    }

    func testKeepAtLimitCreatesOneMacDownloadAndLocalPreparation() async throws {
        let runner = CloudKeepRunner(digest: digest)
        let rig = try await makeRig([Spec(guid: "ep")], runner: runner, downloads: true)
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        rig.model.setCloudCaps(rollingUSD: 0.01)
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        await rig.model.waitForPodcastOperations()
        await rig.model.waitForPodcastPreparationOperationsForTesting()
        XCTAssertEqual(rig.launcher.launchCount, 0)
        XCTAssertEqual(rig.downloadCounter?.count, 1)
        let entries = try await WiltedCloudSpendLedger(directory: rig.directory).entries(now: clock.now)
            .filter(\.isPrepare)
        XCTAssertTrue(entries.isEmpty)
        let requests = await runner.leastRequests()
        let local = requests.filter { $0.object["operation"] == nil && $0.object["audioPath"] != nil }
        XCTAssertEqual(local.count, 1)
        XCTAssertNil(local.first?.object["cloudTranscript"])
        let ticket = try await requirePreparationTicket(rig, id)
        let snapshot = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: try XCTUnwrap(ticket.policySnapshot))
        XCTAssertEqual(snapshot.cloudLimitTakeover, true)
        XCTAssertNil(snapshot.cloudRequest)
    }

    // MARK: Recovery, reload and discard

    func testFourRelaunchesDuringOneRunLeaveTicketPendingAndResultStillSaves() async throws {
        let requestID = "44444444-5555-4666-8777-888888888888"
        let runner = CloudKeepRunner(digest: digest)
        let at = Timestamp(clock.now)
        let rig = try await makeRig([Spec(guid: "ep")], runner: runner, seed: { store, ids in
            let id = try ItemID(rawValue: ids["ep"]!)
            let data = try cloudKeepPolicyData(
                in: store.mediaDirectory.deletingLastPathComponent(), requestID: requestID)
            _ = try await store.admitEpisode(
                EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .manual, decidedAt: at),
                workTicketKinds: [], requestedAt: at, cloudPreparationSnapshot: data)
        })
        let id = rig.ids["ep"]!
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertEqual(rig.launcher.launchCount, 1)
        var lastRig = rig
        for launch in 0..<4 {
            await lastRig.model.cloudPrepareTrackerStorage?.stop()
            await runner.setCheck(launch == 3 ? .finished : .running("transcribing"))
            let next = try await makeRig([Spec(guid: "ep")], directory: rig.directory, existing: true,
                                         runner: runner, preferences: nil)
            addTeardownBlock { [model = next.model] in
                await model.cloudPrepareTrackerStorage?.stop()
                await model.close()
            }
            await next.model.cloudPrepareTrackerStorage?.poll()
            let ticket = try await requirePreparationTicket(next, id)
            if launch < 3 {
                XCTAssertEqual(ticket.state, .pending, "launch \(launch)")
                XCTAssertEqual(ticket.attemptCount, 0, "launch \(launch)")
                XCTAssertEqual(next.launcher.launchCount, 0, "relaunch does not start again")
            } else {
                XCTAssertEqual(ticket.state, .succeeded, "the fourth relaunch collected and saved")
            }
            lastRig = next
        }
    }

    func testFlaggedLookalikeStartsNothingUntilCleared() async throws {
        let first = try PodcastEpisode(
            itemID: try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "one",
                enclosureURL: URL(string: "https://example.test/one.mp3")!),
            feedID: try ItemID.derivePodcastFeed(from: feedURL), feedURL: feedURL, rssGUID: "one",
            title: "Same Title", publishedTime: created,
            enclosureURL: URL(string: "https://example.test/one.mp3")!, enclosureMediaType: "audio/mpeg",
            durationSeconds: 3_600, createdAt: created)
        let second = try PodcastEpisode(
            itemID: try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "two",
                enclosureURL: URL(string: "https://example.test/two.mp3")!),
            feedID: first.feedID, feedURL: feedURL, rssGUID: "two",
            title: "Same Title", publishedTime: created,
            enclosureURL: URL(string: "https://example.test/two.mp3")!, enclosureMediaType: "audio/mpeg",
            durationSeconds: 3_600, createdAt: created)
        let rig = try await makeRig([], downloads: true)
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        _ = try await rig.store.admitPodcastEpisodes([first, second], admission: .incremental, claimingNewest: 5)
        await rig.model.reloadLibraryRows()
        let flagged = try XCTUnwrap(rig.model.episodes.first { $0.id == second.itemID.rawValue })
        XCTAssertNotNil(flagged.possibleDuplicateOf)
        _ = try await rig.model.commitManualKeep([flagged], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let heldTicket = try await preparationTicket(rig, second.itemID.rawValue)
        XCTAssertNil(heldTicket)
        XCTAssertEqual(rig.launcher.launchCount, 0)
        await rig.model.refreshPodcastQueueState()
        let done = await rig.model.finishPossibleDuplicateDifferent(second.itemID.rawValue)
        XCTAssertTrue(done)
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let ticket = try await requirePreparationTicket(rig, second.itemID.rawValue)
        XCTAssertNotNil(ticket.cloudPreparationMark)
        XCTAssertEqual(rig.launcher.launchCount, 1)
    }

    func testUndoOfAppliedShowRulesDiscardsStartedRun() async throws {
        let rig = try await makeRig(
            [Spec(guid: "ep")], feedPolicy: FeedAutomationPolicy(autoKeep: .on, autoPrepare: .on))
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let rules = EpisodeMatchRules(rules: [
            EpisodeMatchRule(field: .title, includePattern: "Episode", action: .keep)
        ])
        let result = try await rig.model.applyFeedRules(
            feedID: rig.feedID.rawValue, rules: rules, progress: { _, _ in })
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertEqual(rig.launcher.launchCount, 1)
        let before = try await requirePreparationTicket(rig, id)
        XCTAssertNotNil(before.cloudPreparationMark)
        _ = try await rig.model.undoFeedRules(try XCTUnwrap(result.undo))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let after = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(after.state, .cancelled)
        XCTAssertEqual(rig.launcher.launchCount, 1, "Undo discards, never restarts")
    }

    func testTwoKeepsInQuickSuccessionMakeOneRun() async throws {
        let rig = try await makeRig([Spec(guid: "ep")])
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        _ = try await rig.model.commitManualKeep([episode], store: rig.store,
                                                 at: Timestamp(clock.now.addingTimeInterval(1)))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertEqual(rig.launcher.launchCount, 1)
        let entries = try await WiltedCloudSpendLedger(directory: rig.directory).entries(now: clock.now)
            .filter(\.isPrepare)
        XCTAssertEqual(entries.count, 1)
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.cloudPreparationMark?.requestID, entries.first?.requestID)
        let download = try await rig.store.workTicket(kind: .podcastDownload, subjectID: id)
        XCTAssertNil(download)
    }

    func testFinishedFailedTicketKeptAgainGetsNewRequestID() async throws {
        let oldID = "55555555-6666-4777-8888-999999999999"
        let at = Timestamp(clock.now)
        let rig = try await makeRig([Spec(guid: "ep")], seed: { store, ids in
            let id = try ItemID(rawValue: ids["ep"]!)
            let data = try cloudKeepPolicyData(
                in: store.mediaDirectory.deletingLastPathComponent(), requestID: oldID)
            _ = try await store.admitEpisode(
                EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .manual, decidedAt: at),
                workTicketKinds: [], requestedAt: at, cloudPreparationSnapshot: data)
            _ = try await store.applyWorkTicketTransition(
                kind: .podcastPreparation, subjectID: id.rawValue, to: .failed,
                failureKind: PodcastDownloadFailureKind.retryable.rawValue,
                lastFailureMessage: "stopped", at: Timestamp(at.date.addingTimeInterval(1)))
        })
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let id = rig.ids["ep"]!
        let before = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(before.state, .failed)
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store,
                                                 at: Timestamp(clock.now.addingTimeInterval(2)))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let after = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(after.state, .pending)
        XCTAssertNotEqual(after.cloudPreparationMark?.requestID, oldID)
        XCTAssertEqual(after.attemptCount, 0)
    }

    func testLibraryReloadDuringRunKeepsRowState() async throws {
        let rig = try await makeRig([Spec(guid: "ep")], runner: CloudKeepRunner(digest: digest))
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertEqual(rig.model.episodes.first { $0.id == id }?.preparationState,
                       .preparing(stage: WiltedCloudPrepareStageText.fallback))
        await rig.runner.setCheck(.running("transcribing"))
        // One poll may join a background poll that read the earlier stage.
        try await eventually("the transcribing stage") {
            await rig.model.cloudPrepareTrackerStorage?.poll()
            return rig.model.episodes.first { $0.id == id }?.preparationState
                == .preparing(stage: "On Google: transcribing")
        }
        await rig.model.reloadLibraryRows()
        XCTAssertEqual(rig.model.episodes.first { $0.id == id }?.preparationState,
                       .preparing(stage: "On Google: transcribing"))
    }

    // MARK: Cancel, On this Mac and readers

    func testKeepWithOnThisMacCreatesSameLocalTicketsAndNoCloudRequest() async throws {
        let rig = try await makeRig(
            [Spec(guid: "ep")],
            settings: makeSettings(transcription: .parakeet),
            feedPolicy: FeedAutomationPolicy(autoDownload: .on, autoPrepare: .on), downloads: true)
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        let outcome = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        XCTAssertEqual(outcome.downloads.map(\.id), [id])
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let tickets = try await rig.store.workTickets()
        XCTAssertEqual(tickets.map(\.kind), [.podcastDownload])
        XCTAssertNil(tickets.first?.policySnapshot)
        XCTAssertEqual(rig.launcher.launchCount, 0)
        let entries = try await WiltedCloudSpendLedger(directory: rig.directory).entries(now: clock.now)
            .filter(\.isPrepare)
        XCTAssertTrue(entries.isEmpty)
    }

    func testUnstartedMarkedTicketBecomesDownloadAndPrepareWhenTranscriptionIsOnThisMac() async throws {
        let requestID = "66666666-7777-4888-8999-aaaaaaaaaaaa"
        let runner = CloudKeepRunner(digest: digest)
        let at = Timestamp(clock.now)
        let rig = try await makeRig(
            [Spec(guid: "ep")], settings: makeSettings(transcription: .parakeet), runner: runner,
            downloads: true, seed: { store, ids in
                let id = try ItemID(rawValue: ids["ep"]!)
                let data = try cloudKeepPolicyData(
                    in: store.mediaDirectory.deletingLastPathComponent(), requestID: requestID)
                _ = try await store.admitEpisode(
                    EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .manual, decidedAt: at),
                    workTicketKinds: [], requestedAt: at, cloudPreparationSnapshot: data)
            })
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        await rig.model.waitForCloudPreparationOperationsForTesting()
        await rig.model.waitForPodcastOperations()
        await rig.model.waitForPodcastPreparationOperationsForTesting()
        XCTAssertEqual(rig.launcher.launchCount, 0)
        let entries = try await WiltedCloudSpendLedger(directory: rig.directory).entries(now: clock.now)
            .filter(\.isPrepare)
        XCTAssertTrue(entries.isEmpty)
        XCTAssertEqual(rig.downloadCounter?.count, 1)
        let requests = await runner.leastRequests()
        let local = requests.filter { $0.object["operation"] == nil && $0.object["audioPath"] != nil }
        XCTAssertEqual(local.count, 1)
        XCTAssertNil(local.first?.object["cloudTranscript"])
    }

    func testRetentionQueueRestoreAndPrepareAgainLeaveKeptEpisodeIntact() async throws {
        let rig = try await makeRig([Spec(guid: "ep")])
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let itemID = try ItemID(rawValue: id)
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        try await rig.store.addPodcastQueueEpisode(itemID)
        _ = try await rig.store.prunePreparationHistoryAndFetchOpenRuns()
        XCTAssertFalse(rig.model.canPrepareAgain(try XCTUnwrap(rig.model.episodes.first { $0.id == id })))
        rig.model.prepareAgain(try XCTUnwrap(rig.model.episodes.first { $0.id == id }))
        await rig.model.reloadLibraryRows()
        let storedEpisode = try await rig.store.podcastEpisode(for: itemID)
        let keptDecision = try await rig.store.episodeDecision(for: itemID)
        let ticket = try await preparationTicket(rig, id)
        XCTAssertNotNil(storedEpisode)
        XCTAssertEqual(keptDecision?.decision, .keep)
        XCTAssertNotNil(ticket)
        XCTAssertEqual(rig.launcher.launchCount, 1)
    }
}

func cloudKeepPolicyData(in directory: URL, requestID: String) throws -> Data {
    let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
    guard let config = PodcastCloudTranscriptionConfig.load(from: url) else {
        throw NSError(domain: "cloud-keep-test", code: 1)
    }
    let policy = PodcastPreparationPolicySnapshot(
        transcriptPolicy: .noLocalSTT, transcriptionModel: .cloud,
        cloudTranscription: config, removeAds: false
    ).withCloudRequest(PodcastCloudRequestMark(
        requestID: requestID, adFinding: .adRemovalOff, spelling: .off))
    return try JSONEncoder().encode(policy)
}

struct CloudKeepRecorded: @unchecked Sendable {
    let object: [String: Any]
}

// MARK: - Test worker and runner

actor CloudKeepRunner: PodcastPipelineRunning {
    enum CheckMode: Sendable {
        case running(String?)
        case finished
        case failed(String)
    }

    private let digest: String
    // No stage by default, so a background poll never changes the row under a test.
    private var checkMode: CheckMode = .running(nil)
    private var recorded: [CloudKeepRecorded] = []

    init(digest: String) { self.digest = digest }

    func setCheck(_ mode: CheckMode) { checkMode = mode }

    func leastRequests() -> [CloudKeepRecorded] { recorded }

    func handle(_ request: Data) async throws -> Data {
        let object = (try? JSONSerialization.jsonObject(with: request) as? [String: Any]) ?? [:]
        recorded.append(CloudKeepRecorded(object: object))
        switch object["operation"] as? String {
        case "cloud-check":
            let ids = object["requestIDs"] as? [String] ?? []
            var runs: [String: [String: Any]] = [:]
            for id in ids { runs[id] = checkRun() }
            return checkResponse(runs)
        case "cloud-collect":
            guard let outputPath = object["outputPath"] as? String else {
                throw PodcastPreparationError.malformedWorkerResponse("no outputPath")
            }
            let bytes = Data("cloud-keep-output".utf8)
            try bytes.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
            let requestID = object["requestID"] as? String ?? ""
            return try collectAnswer(requestID: requestID, outputPath: outputPath, bytes: bytes)
        case "cloud-discard":
            return discardAnswer(ok: true)
        default:
            throw PodcastPreparationError.workerFailed(code: "test-local", message: "test stops local work")
        }
    }

    func run(
        request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        try await handle(request)
    }

    private func checkRun() -> [String: Any] {
        switch checkMode {
        case .running(let stage):
            return [
                "state": "running", "stage": stage.map { $0 as Any } ?? NSNull(), "failure": NSNull(),
                "claimedExecution": "exec-keep", "discarded": false, "executions": [],
                "usage": NSNull(), "unansweredRequests": NSNull(), "outputByteCount": NSNull(),
                "audioSeconds": NSNull(),
            ]
        case .finished:
            return finishedRun(executions: [executionRow(
                name: "exec-keep", start: prepareBase, end: prepareBase.addingTimeInterval(10))])
        case .failed(let code):
            return failedRun(code, executions: [executionRow(
                name: "exec-keep", start: prepareBase, end: prepareBase.addingTimeInterval(10))])
        }
    }

    private func collectAnswer(requestID: String, outputPath: String, bytes: Data) throws -> Data {
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let worker: [String: Any] = [
            "ok": true, "protocolVersion": 2, "timing": "none",
            "audioPath": outputPath, "audioChanged": false,
            "durationSeconds": 60.0, "text": "", "cues": [],
            "removedSeconds": 0.0, "adSegments": [], "keepIntervals": [],
            "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()],
        ]
        let document: [String: Any] = [
            "schema": 1, "ok": true, "requestID": requestID,
            "sourceSHA256": hash, "byteCount": bytes.count, "audioSeconds": 60.0,
            "cues": [], "chapters": [], "imageDigest": digest,
            "ads": ["outcome": "off", "failure": NSNull(), "breaks": [], "rejected": []],
            "spelling": ["requested": false, "replies": [], "failures": []],
            "model": "gemini-helium", "worker": worker,
            "output": ["sha256": hash, "byteCount": bytes.count, "changed": false],
        ]
        return try JSONSerialization.data(withJSONObject: [
            "ok": true, "operation": "cloud-collect", "protocolVersion": 2,
            "requestID": requestID, "bytesTransferred": bytes.count,
            "audioPath": outputPath, "result": document,
        ])
    }
}
