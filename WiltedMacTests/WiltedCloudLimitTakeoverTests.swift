import Darwin
import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Local takeover at the 30-day Cloud limit, waiting on open reservations,
/// local-only Off-peak and after-Quit helper, and fail-closed errors
/// (W-INV-053, W-INV-054). Fake workers and temporary state directories only.
@MainActor
final class WiltedCloudLimitTakeoverTests: XCTestCase {
    private let digest = "sha256:" + String(repeating: "a", count: 64)
    private let otherDigest = "sha256:" + String(repeating: "b", count: 64)
    private let rate = WiltedCloudPricing.usdPerExecutionSecond
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))

    // MARK: 1. Settled spend triggers local takeover with lastLocalTranscriptionModel

    func testSettledSpendTriggersLocalTakeoverWithLastLocalModelAndNoCloudCall() async throws {
        let runner = TakeoverRecordingRunner(holdFirst: true)
        let (model, _, directory, ids) = try await makeModel(["ep1", "ep2"], runner: runner)
        try writeCloudConfig(in: directory)
        model.managedAssets = await fakeAssets(cohereState: "installed")
        await model.selectTranscriptionModel(.cohere2BQ4)
        await model.selectTranscriptionModel(.cloud)
        model.setCloudCaps(rollingUSD: 0.12)

        // Settled spending ($0.10) + this 10-second episode's worst case ($0.0264) > $0.12 -> limitReached.
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let prior = try await ledger.reserve(
            episodeID: "earlier", duration: nil, caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 5))
        try await ledger.settle(id: prior.id, seconds: 0.10 / rate, executionName: "prior-exec")

        let ep1 = try XCTUnwrap(model.episodes.first { $0.id == ids["ep1"] })
        model.admitAutomaticPreparation(for: ep1, at: Date())
        await runner.waitForCalls(1)

        // While local takeover runs: row says "Preparing on this Mac: Cloud limit reached",
        // Cloud job lock is released, and cloudPreparationEpisodes does not contain it.
        XCTAssertEqual(
            model.episodes.first { $0.id == ep1.id }?.preparationState,
            .preparing(stage: WiltedMacModel.cloudLimitTakeoverStage))
        let larder = WiltedMacLarderView(model: model, paneMode: .side, policyBoard: nil)
        let liveEpisode = try XCTUnwrap(model.episodes.first { $0.id == ep1.id })
        XCTAssertEqual(larder.activeStatusLabel(for: liveEpisode), "Preparing on this Mac: Cloud limit reached")
        XCTAssertFalse(model.cloudPreparationEpisodes.contains(ep1.id),
                       "local takeover leaves cloudPreparationEpisodes before local work")
        let lock = try await WiltedCloudJobLock.acquire(directory: directory, waitLimit: 0.2)
        lock.release()

        await runner.releaseHeld()
        await model.waitForPodcastPreparationOperationsForTesting()

        let requests = await runner.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(requests[0].hasCloudTranscript, "no Cloud call was made")
        XCTAssertEqual(requests[0].alignedTranscriptModel, PodcastTranscriptionModel.cohere2BQ4ModelID,
                       "used lastLocalTranscriptionModel (Cohere)")
        let afterLedger = try await ledger.entries()
        XCTAssertEqual(afterLedger.map(\.episodeID), ["earlier"], "no Cloud reservation was written for ep1")

        // Next episode tries Google Cloud again once cap has headroom.
        model.setCloudCaps(rollingUSD: 5.00)
        let ep2 = try XCTUnwrap(model.episodes.first { $0.id == ids["ep2"] })
        model.admitAutomaticPreparation(for: ep2, at: Date())
        await model.waitForPodcastPreparationOperationsForTesting()
        let allRequests = await runner.requests
        XCTAssertEqual(allRequests.count, 2)
        XCTAssertTrue(allRequests[1].hasCloudTranscript, "the next episode tries Google Cloud again")
    }

    func testTakeoverFallsBackToParakeetWhenRememberedCohereIsUnavailable() async throws {
        let runner = TakeoverRecordingRunner()
        let (model, _, directory, ids) = try await makeModel(["ep1"], runner: runner)
        try writeCloudConfig(in: directory)
        model.managedAssets = await fakeAssets(cohereState: "installed")
        await model.selectTranscriptionModel(.cohere2BQ4)
        await model.selectTranscriptionModel(.cloud)
        // Cohere is now unavailable; fallback must use Parakeet without losing the remembered model.
        model.managedAssets = await fakeAssets(cohereState: "missing")
        model.setCloudCaps(rollingUSD: 0.01)

        let ep1 = try XCTUnwrap(model.episodes.first { $0.id == ids["ep1"] })
        model.admitAutomaticPreparation(for: ep1, at: Date())
        await model.waitForPodcastPreparationOperationsForTesting()

        let requests = await runner.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(requests[0].hasCloudTranscript)
        XCTAssertEqual(
            requests[0].alignedTranscriptModel,
            PodcastTranscriptionPrecision.sixteenBit.alignedTranscriptModel)
        XCTAssertEqual(model.lastLocalTranscriptionModel, .cohere2BQ4,
                       "fallback to Parakeet never overwrites the remembered local model")
    }

    // MARK: 2. Open reservations wait (limitBusy) and start on Cloud after settling

    func testOpenReservationBlocksWithLimitBusyThenStartsOnCloudOnceSettled() async throws {
        let runner = TakeoverRecordingRunner()
        let (model, _, directory, ids) = try await makeModel(["ep1"], runner: runner)
        try writeCloudConfig(in: directory)
        await model.selectTranscriptionModel(.cloud)
        model.setCloudCaps(rollingUSD: 0.24)

        // The open reservation holds $0.2244 and ep1 could cost $0.0264: together over $0.24,
        // with nothing settled, so ep1 gets limitBusy.
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let open = try await ledger.reserve(
            episodeID: "in-flight", duration: nil, caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 5))

        let ep1 = try XCTUnwrap(model.episodes.first { $0.id == ids["ep1"] })
        model.admitAutomaticPreparation(for: ep1, at: Date())
        await model.waitForPodcastPreparationOperationsForTesting()

        let beforeCalls = await runner.requests.count
        XCTAssertEqual(beforeCalls, 0, "ep1 waits instead of running locally or on Cloud")
        XCTAssertTrue(model.isWaitingForCloudLimitSettlement(ep1.id))
        XCTAssertFalse(model.cloudPreparationEpisodes.contains(ep1.id))
        let lock = try await WiltedCloudJobLock.acquire(directory: directory, waitLimit: 0.2)
        lock.release()

        // Settling the open reservation for $0.0044 frees the 30-day budget; ep1 wakes up on Cloud.
        try await ledger.settle(id: open.id, seconds: 100, executionName: "in-flight-exec")
        await runner.waitForCalls(1)
        await model.waitForPodcastPreparationOperationsForTesting()

        let requests = await runner.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(requests[0].hasCloudTranscript, "ep1 started on Google Cloud after settlement")
        XCTAssertFalse(model.isWaitingForCloudLimitSettlement(ep1.id))
    }

    func testWaitingPrepareAgainKeepsItsRowAndCanBeStopped() async throws {
        let runner = TakeoverRecordingRunner()
        let (model, episode, _) = try await makeWaitingModel(runner: runner) { model, episode in
            model.prepareEpisode(
                episode, policySnapshot: PodcastPreparationPolicySnapshot(
                    transcriptPolicy: .noLocalSTT, removeAds: false),
                keepsReady: true)
        }
        XCTAssertEqual(model.prepareAgainRows[episode.id]?.phase, .waiting, "the row still says it is waiting")
        XCTAssertTrue(model.cancelCloudLimitBusyWaiter(episode.id))
        XCTAssertNil(model.prepareAgainRows[episode.id])
        XCTAssertFalse(model.isWaitingForCloudLimitSettlement(episode.id))
    }

    func testOnlyTheSettlementWatchRestartsAWaitingRun() async throws {
        let runner = TakeoverRecordingRunner()
        let (model, episode, _) = try await makeWaitingModel(runner: runner) { model, episode in
            model.prepareEpisode(episode)
        }
        let later = Date().addingTimeInterval(3_600)
        model.startEligibleAutomaticPreparations(at: later)
        await model.startDeferredPreparationsForCloud(at: later)
        XCTAssertNil(model.podcastPreparationTasks[episode.id], "no automatic pass takes over a manual run")
        XCTAssertTrue(model.isWaitingForCloudLimitSettlement(episode.id))
        XCTAssertTrue(model.deferredAutomaticPreparations.contains { $0.episodeID == episode.id })
    }

    func testAWaitingAutomaticRunGoesBackToOffPeakWhenTheMacIsChosen() async throws {
        let runner = TakeoverRecordingRunner()
        let window = try offPeakPolicy(startHour: 22, endHour: 6)
        let (model, episode, store) = try await makeWaitingModel(runner: runner, processing: window) { model, episode in
            model.admitAutomaticPreparation(for: episode, at: Date())
        }
        model.updateAutomationSettings { $0.settingTranscriptionModel(.parakeet) }
        await model.retryCloudLimitBusyWaiters()
        await model.waitForPodcastPreparationOperationsForTesting()

        let calls = await runner.requests.count
        XCTAssertEqual(calls, 0, "work on this Mac waits for the window")
        XCTAssertFalse(model.isWaitingForCloudLimitSettlement(episode.id))
        XCTAssertTrue(model.isDeferredForOffPeak(episode.id))
        var ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: episode.id)
        for _ in 0..<200 where ticket?.requestSequence != model.preparationRequestSequences[episode.id] {
            try await Task.sleep(for: .milliseconds(10))
            ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: episode.id)
        }
        let saved = try XCTUnwrap(ticket)
        XCTAssertEqual(saved.requestSequence, model.preparationRequestSequences[episode.id])
        XCTAssertEqual(saved.state, .pending)
        let processing = try JSONDecoder().decode(
            WiltedAutomationProcessingPolicy.self, from: try XCTUnwrap(saved.processingPolicy))
        XCTAssertTrue(processing.isOffPeak, "the saved ticket waits for the window after a relaunch too")
    }

    func testTheSettlementWatchDoesNotKeepTheModelAlive() async throws {
        let holding = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { holding.cancel() }
        weak var released: WiltedMacModel?
        do {
            let model = WiltedMacModel(
                arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("takeover-watch"),
                preferences: WiltedMacTestPreferences.ephemeral())
            model.podcastPreparationTasks["waiting"] = holding
            model.cloudLimitBusyWaiters = [WiltedMacModel.CloudLimitBusyWaiter(
                episodeID: "waiting", requestSequence: 1,
                policySnapshot: PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false),
                again: nil, keepsReady: false, automatic: true, processingPolicy: .immediate, scheduledAt: nil)]
            model.armCloudSpendSettlementWatch()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(model.cloudLimitBusyWaiters.isEmpty, "the watch is still waiting")
            // The test harness holds every model it registers until teardown.
            let root = try XCTUnwrap(model.registeredTestRoot)
            WiltedMacTemporaryState.unregister(model, forTestRoot: root)
            released = model
        }
        for _ in 0..<200 where released != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(released)
    }

    // MARK: 3. Off-peak takeover waits for window and runs locally after relaunch; Immediate starts at once

    func testOffPeakTakeoverWaitsForWindowAndRunsLocallyAfterRelaunchWithCloudStillSelected() async throws {
        let directory = wiltedTemporaryDirectory("takeover-offpeak-relaunch")
        try writeCloudConfig(in: directory)
        let preferences = WiltedMacTestPreferences.ephemeral()
        let window = try offPeakPolicy(startHour: 22, endHour: 6)
        let noon = try XCTUnwrap(Calendar.current.date(
            from: DateComponents(year: 2026, month: 12, day: 22, hour: 12, minute: 0)))
        let opening = try XCTUnwrap(Calendar.current.date(
            from: DateComponents(year: 2026, month: 12, day: 22, hour: 22, minute: 0)))

        let runner1 = TakeoverRecordingRunner()
        let (model1, store1, _, ids) = try await makeModel(
            ["ep1"], runner: runner1, directory: directory, preferences: preferences,
            processing: window, downloadDate: noon.addingTimeInterval(-600))
        let ep1ID = try XCTUnwrap(ids["ep1"])
        await model1.selectTranscriptionModel(.cloud)
        model1.setCloudCaps(rollingUSD: 0.01)

        let ep1 = try XCTUnwrap(model1.episodes.first { $0.id == ep1ID })
        model1.admitAutomaticPreparation(for: ep1, at: noon)
        await model1.waitForPodcastPreparationOperationsForTesting()

        let firstCalls = await runner1.requests.count
        XCTAssertEqual(firstCalls, 0, "under Off-peak, local takeover waits for the window")
        XCTAssertTrue(model1.isDeferredForOffPeak(ep1ID))
        XCTAssertTrue(model1.isDeferredCloudLimitTakeover(ep1ID))
        let larder = WiltedMacLarderView(model: model1, paneMode: .side, policyBoard: nil)
        XCTAssertEqual(
            larder.deferredPresentation(for: ep1).statusLine,
            "Waiting for off-peak · On this Mac")
        let rawTicket = try await store1.workTicket(kind: .podcastPreparation, subjectID: ep1ID)
        let savedTicket = try XCTUnwrap(rawTicket)
        XCTAssertEqual(savedTicket.state, .pending)
        let savedPolicy = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: try XCTUnwrap(savedTicket.policySnapshot))
        XCTAssertEqual(savedPolicy.cloudLimitTakeover, true)
        await model1.close()

        // Relaunch with Google Cloud STILL selected and cap raised (proving the flag keeps it local).
        let runner2 = TakeoverRecordingRunner()
        let relaunched = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            podcastDownloadTransportFactory: {
                FailingPodcastDownloadTransport(enclosureURL: URL(string: "https://example.test/x.mp3")!, statusCode: 404)
            },
            podcastPipelineRunnerFactory: { runner2 }, preferences: preferences)
        addTeardownBlock { await relaunched.close() }
        relaunched.startStoreBootstrap()
        await relaunched.waitForStoreBootstrap()
        relaunched.stopAutomationTicker()
        relaunched.setCloudCaps(rollingUSD: 5.00)
        XCTAssertEqual(relaunched.automationSettings.transcriptionModel, .cloud)
        XCTAssertTrue(relaunched.isDeferredForOffPeak(ep1ID), "relaunch keeps the takeover deferred for Off-peak")
        XCTAssertTrue(relaunched.isDeferredCloudLimitTakeover(ep1ID))
        let beforeWindowCalls = await runner2.requests.count
        XCTAssertEqual(beforeWindowCalls, 0)

        // Window opens while Google Cloud is still selected -> runs locally on this Mac!
        try await relaunched.runOffPeakOpening(opening, session: nil, now: { opening })
        await relaunched.waitForPodcastPreparationOperationsForTesting()
        let afterWindowRequests = await runner2.requests
        XCTAssertEqual(afterWindowRequests.count, 1, "the flagged takeover ran when the Off-peak window opened")
        XCTAssertFalse(afterWindowRequests[0].hasCloudTranscript, "ran locally, not on Cloud")
    }

    func testImmediateTakeoverStartsAtOnce() async throws {
        let runner = TakeoverRecordingRunner()
        let (model, _, directory, ids) = try await makeModel(["ep1"], runner: runner, processing: .immediate)
        try writeCloudConfig(in: directory)
        await model.selectTranscriptionModel(.cloud)
        model.setCloudCaps(rollingUSD: 0.01)

        let ep1 = try XCTUnwrap(model.episodes.first { $0.id == ids["ep1"] })
        model.admitAutomaticPreparation(for: ep1, at: Date())
        await model.waitForPodcastPreparationOperationsForTesting()

        let requests = await runner.requests
        XCTAssertEqual(requests.count, 1, "under Immediate, local takeover starts at once")
        XCTAssertFalse(requests[0].hasCloudTranscript)
        XCTAssertFalse(model.isDeferredForOffPeak(ep1.id))
    }

    // MARK: 4. Missing setup, changed image, unreadable ledger fail closed (no local run)

    func testMissingSetupChangedImageAndUnreadableLedgerStartNoLocalRun() async throws {
        // 4a. Missing setup
        do {
            let runner = TakeoverRecordingRunner()
            let (model, _, _, ids) = try await makeModel(["missing"], runner: runner)
            model.updateAutomationSettings { $0.settingTranscriptionModel(.cloud) }
            let ep = try XCTUnwrap(model.episodes.first { $0.id == ids["missing"] })
            model.prepareEpisode(ep)
            await model.waitForPodcastPreparationOperationsForTesting()
            let calls = await runner.requests.count
            XCTAssertEqual(calls, 0, "missing setup never triggers local takeover")
            XCTAssertEqual(model.preparationFailureCauses[ep.id], WiltedCloudNotSetUp.reason)
        }

        // 4b. Changed image digest
        do {
            let runner = TakeoverRecordingRunner()
            let (model, _, directory, ids) = try await makeModel(["changed"], runner: runner)
            try writeCloudConfig(in: directory, digest: digest)
            await model.selectTranscriptionModel(.cloud)
            let ep = try XCTUnwrap(model.episodes.first { $0.id == ids["changed"] })
            let admitted = PodcastPreparationPolicySnapshot(
                transcriptPolicy: .bestAvailable, transcriptionModel: .cloud,
                cloudTranscription: try XCTUnwrap(model.cloudTranscriptionConfiguration), removeAds: true)
            // Change the on-disk config image digest before admission checks it.
            try writeCloudConfig(in: directory, digest: otherDigest)
            var lock: WiltedCloudJobLock? = try await WiltedCloudJobLock.acquire(directory: directory)
            do {
                // The handler that starts a takeover must pass this refusal on.
                _ = try await model.admitOrHandleForegroundCloudSpend(
                    policy: admitted, admittedPolicy: admitted, admittedPolicyData: nil,
                    admittedProcessingData: nil, processingPolicy: nil, episode: ep, again: nil,
                    keepsReady: false, automatic: false, scheduledAt: nil, cloudJobLock: &lock,
                    windowRecord: WiltedOffPeakEpisodeRecord(
                        directory: directory, opening: nil, itemID: ep.id, title: ep.title))
                XCTFail("changed image must fail closed")
            } catch let refusal as WiltedCloudSpendRefusal {
                XCTAssertEqual(refusal.kind, .imageChanged)
            }
            lock?.release()
            let calls = await runner.requests.count
            XCTAssertEqual(calls, 0, "changed image never triggers local takeover")
        }

        // 4c. Unreadable ledger
        do {
            let runner = TakeoverRecordingRunner()
            let (model, _, directory, ids) = try await makeModel(["corrupt"], runner: runner)
            try writeCloudConfig(in: directory, digest: digest)
            await model.selectTranscriptionModel(.cloud)
            let path = directory.appendingPathComponent(WiltedCloudSpendLedger.fileName)
            try Data("corrupt-json-line\n".utf8).write(to: path)
            _ = Darwin.chmod(path.path, 0o600)

            let ep = try XCTUnwrap(model.episodes.first { $0.id == ids["corrupt"] })
            model.prepareEpisode(ep)
            await model.waitForPodcastPreparationOperationsForTesting()
            let calls = await runner.requests.count
            XCTAssertEqual(calls, 0, "unreadable ledger never triggers local takeover")
            XCTAssertEqual(model.preparationFailureCauses[ep.id], "Cloud spending could not be checked")
        }
    }

    // MARK: 5. After-Quit helper never starts Cloud work, runs flagged local takeover locally

    func testAfterQuitHelperStartsNoCloudJobAndRunsFlaggedTakeoverLocally() async throws {
        let directory = wiltedTemporaryDirectory("takeover-after-quit")
        try writeCloudConfig(in: directory)
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let now = try XCTUnwrap(Calendar.current.date(
            from: DateComponents(year: 2026, month: 12, day: 22, hour: 22, minute: 0)))
        let window = try offPeakPolicy(startHour: 22, endHour: 6)
        let preferences = WiltedMacTestPreferences.ephemeral()
        let runner = TakeoverRecordingRunner()
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            podcastPipelineRunnerFactory: { runner },
            preferences: preferences, backgroundExecution: true)
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: window,
            transcriptPolicy: .noLocalSTT, removeAds: false
        ).settingTranscriptionModel(.cloud))

        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/bg-takeover.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let ts = Timestamp(now.addingTimeInterval(-600))
        try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "BG", createdAt: ts))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: ts))

        let plainID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "plain", enclosureURL: URL(string: "https://media.example.test/plain.mp3")!)
        let flaggedID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "flagged", enclosureURL: URL(string: "https://media.example.test/flagged.mp3")!)
        for (id, guid) in [(plainID, "plain"), (flaggedID, "flagged")] {
            try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
                episodeID: id, guid: guid, feedID: feedID, feedURL: feedURL,
                enclosureURL: URL(string: "https://media.example.test/\(guid).mp3")!,
                directory: directory, store: store, created: ts)
        }
        model.store = store
        model.configurePreparationPipeline(store, background: true)

        let plainPolicy = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        let flaggedPolicy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .noLocalSTT, removeAds: false, cloudLimitTakeover: true)
        try await store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: plainID.rawValue,
            policySnapshot: try JSONEncoder().encode(plainPolicy),
            processingPolicy: try JSONEncoder().encode(window), requestedAt: ts, requestSequence: 1)
        try await store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: flaggedID.rawValue,
            policySnapshot: try JSONEncoder().encode(flaggedPolicy),
            processingPolicy: try JSONEncoder().encode(window), requestedAt: ts, requestSequence: 2)

        guard case let .offPeak(offPeak) = window else { throw XCTSkip("unreachable") }
        let session = WiltedBackgroundSession(directory: directory, enabled: { true })
        let candidates = try await model.savedOffPeakPreparationCandidates(
            in: store, opening: now, window: offPeak, session: session, now: now, members: nil)
        XCTAssertEqual(candidates.count, 2)
        for candidate in candidates {
            try await model.runBackgroundPreparation(
                candidate, pipeline: try XCTUnwrap(model.podcastPreparationPipeline),
                store: store, session: session, now: { now })
        }

        let requests = await runner.requests
        XCTAssertEqual(requests.count, 1, "only the cloudLimitTakeover candidate ran in the helper")
        XCTAssertFalse(requests[0].hasCloudTranscript, "the helper never starts a Cloud job")
        let plainTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: plainID.rawValue)
        XCTAssertEqual(plainTicket?.state, .pending, "the unflagged ticket was skipped without claiming")
        let flaggedTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: flaggedID.rawValue)
        XCTAssertEqual(flaggedTicket?.state, .succeeded, "the flagged takeover ticket completed locally")
        let ledger = try await WiltedCloudSpendLedger(directory: directory).entries()
        XCTAssertTrue(ledger.isEmpty, "the helper wrote no Cloud spend reservation")
    }

    // MARK: 6. Policy snapshot compatibility & digest invariance

    func testCloudLimitTakeoverFlagIsAbsentWhenFalseAndDoesNotChangeDigestOrEncoding() throws {
        let plain = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let explicitlyFalse = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: true, cloudLimitTakeover: false)
        let flagged = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: true, cloudLimitTakeover: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plainData = try encoder.encode(plain)
        let falseData = try encoder.encode(explicitlyFalse)
        XCTAssertEqual(plainData, falseData, "false encodes identically to nil/absent")
        let plainJSON = try XCTUnwrap(String(data: plainData, encoding: .utf8))
        XCTAssertFalse(plainJSON.contains("cloudLimitTakeover"))

        let flaggedData = try encoder.encode(flagged)
        let decoded = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: flaggedData)
        XCTAssertEqual(decoded.cloudLimitTakeover, true)
        XCTAssertEqual(
            PodcastPreparationPipeline.policyDigest(plain),
            PodcastPreparationPipeline.policyDigest(flagged),
            "cloudLimitTakeover never changes the preparation policy digest or cache key")
        XCTAssertEqual(plain.alignedTranscriptModel, flagged.alignedTranscriptModel)
    }

    // MARK: Helpers

    private func offPeakPolicy(startHour: Int, endHour: Int) throws -> WiltedAutomationProcessingPolicy {
        let start = try XCTUnwrap(WiltedAutomationLocalTime(hour: startHour, minute: 0))
        let end = try XCTUnwrap(WiltedAutomationLocalTime(hour: endHour, minute: 0))
        return .offPeak(try XCTUnwrap(WiltedAutomationOffPeakWindow(start: start, end: end)))
    }

    /// A model whose one episode waits because another Cloud run's reservation fills the limit.
    private func makeWaitingModel(
        runner: TakeoverRecordingRunner, processing: WiltedAutomationProcessingPolicy = .immediate,
        start: (WiltedMacModel, WiltedMacEpisode) -> Void
    ) async throws -> (WiltedMacModel, WiltedMacEpisode, LocalLibraryStore) {
        let (model, store, directory, ids) = try await makeModel(["ep1"], runner: runner, processing: processing)
        try writeCloudConfig(in: directory)
        await model.selectTranscriptionModel(.cloud)
        model.setCloudCaps(rollingUSD: 0.24)
        _ = try await WiltedCloudSpendLedger(directory: directory).reserve(
            episodeID: "in-flight", duration: nil, caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 5))
        let episode = try XCTUnwrap(model.episodes.first { $0.id == ids["ep1"] })
        start(model, episode)
        await model.waitForPodcastPreparationOperationsForTesting()
        XCTAssertTrue(model.isWaitingForCloudLimitSettlement(episode.id))
        return (model, episode, store)
    }

    private func writeCloudConfig(in directory: URL, digest imageDigest: String? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let object: [String: Any] = [
            "version": 1, "project": "wilted-test-proj", "region": "us-central1",
            "bucket": "wilted-test-bucket", "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com",
            "imageDigest": imageDigest ?? digest,
        ]
        let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func makeModel(
        _ names: [String], runner: TakeoverRecordingRunner,
        directory: URL? = nil, preferences: UserDefaults? = nil,
        processing: WiltedAutomationProcessingPolicy = .immediate,
        downloadDate: Date? = nil
    ) async throws -> (WiltedMacModel, LocalLibraryStore, URL, [String: String]) {
        let dir = directory ?? wiltedTemporaryDirectory("cloud-takeover")
        let prefs = preferences ?? WiltedMacTestPreferences.ephemeral()
        let feedURL = URL(string: "https://example.test/cloud-takeover.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        var ids: [String: String] = [:]
        for name in names {
            ids[name] = try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: name,
                enclosureURL: URL(string: "https://example.test/\(name).mp3")!).rawValue
        }
        let jobIDs = ids
        let ts = downloadDate.map(Timestamp.init) ?? created
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: dir,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Takeover", createdAt: ts))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: ts))
                for name in names {
                    try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
                        try ItemID(rawValue: jobIDs[name]!), guid: name, feedID: feedID, feedURL: feedURL,
                        enclosureURL: URL(string: "https://example.test/\(name).mp3")!, publishedAt: ts.date,
                        directory: dir, store: store, created: ts)
                }
                return store
            },
            podcastDownloadTransportFactory: {
                FailingPodcastDownloadTransport(enclosureURL: URL(string: "https://example.test/x.mp3")!, statusCode: 404)
            },
            podcastPipelineRunnerFactory: { runner }, preferences: prefs)
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: processing,
            transcriptPolicy: .noLocalSTT, removeAds: false))
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        model.stopAutomationTicker()
        return (model, try XCTUnwrap(model.store), dir, ids)
    }

    private struct NoTransfer: WiltedManagedAssetTransferring {
        func transfer(
            _ artifact: WiltedManagedAssetArtifact, from source: URL?, to destination: URL,
            progress: @escaping @MainActor @Sendable (Int64) -> Void
        ) async throws -> WiltedManagedAssetTransferReceipt {
            throw WiltedManagedAssetError.http
        }
    }

    private func fakeAssets(cohereState: String) async -> WiltedManagedAssets {
        let root = wiltedTemporaryDirectory("takeover-assets")
        let paths = WiltedManagedAssetPaths(
            home: root, applicationSupport: root.appending(path: "app-support", directoryHint: .isDirectory),
            resources: root.appending(path: "resources", directoryHint: .isDirectory),
            toolDirectories: [root.appending(path: "bin", directoryHint: .isDirectory)],
            huggingFaceHub: root.appending(path: "huggingface/hub", directoryHint: .isDirectory),
            speechGPUCohortLock: root.appending(path: "speech-stack/.state/gpu.lock"),
            pythonOverride: root.appending(path: "bin/python"), workerOverride: root.appending(path: "worker.py"),
            pythonPathOverride: root.appending(path: "src", directoryHint: .isDirectory),
            localModelsDirectoryOverride: root.appending(path: "models", directoryHint: .isDirectory))
        let assets = WiltedManagedAssets(paths: paths, transfer: NoTransfer(), daemonStatusReader: { _ in
            ["capabilities": [
                "schema": 1, "stt_models": ["cohere-transcribe-2.0-q4"],
                "cohere": ["runtime_ready": true, "assets": ["cohere-transcribe-2.0-q4": cohereState]],
            ] as [String: Any]]
        })
        await assets.refresh()
        return assets
    }
}

private actor TakeoverRecordingRunner: PodcastPipelineRunning {
    struct RecordedRequest: Sendable {
        let hasCloudTranscript: Bool
        let alignedTranscriptModel: String?
    }

    private let holdFirst: Bool
    private var released = false
    private(set) var requests: [RecordedRequest] = []
    init(holdFirst: Bool = false) { self.holdFirst = holdFirst }
    func releaseHeld() { released = true }
    func waitForCalls(_ count: Int) async {
        for _ in 0..<2_000 where requests.count < count { try? await Task.sleep(for: .milliseconds(10)) }
    }
    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        let payload = (try? JSONSerialization.jsonObject(with: request) as? [String: Any]) ?? [:]
        requests.append(RecordedRequest(
            hasCloudTranscript: payload["cloudTranscript"] != nil,
            alignedTranscriptModel: payload["alignedTranscriptModel"] as? String))
        if holdFirst && requests.count == 1 { while !released { try await Task.sleep(for: .milliseconds(10)) } }
        let audioPath = try XCTUnwrap(payload["audioPath"] as? String)
        return try JSONSerialization.data(withJSONObject: [
            "ok": true, "protocolVersion": 2, "timing": "none", "audioPath": audioPath, "audioChanged": false,
            "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()] as [String: Any],
        ])
    }
}
