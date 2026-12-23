import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

/// Rules about order: a cancel, a removal, a download or a changed setting that
/// lands while something else about the same episode is still being saved.
extension WiltedCloudKeepTests {
    private func rig(
        _ transcription: WiltedAutomationTranscriptionModel = .cloud, settings: WiltedAutomationSettings? = nil,
        downloads: Bool = false, keeps: Bool = true,
        seed: (@Sendable (LocalLibraryStore, [String: String]) async throws -> Void)? = nil
    ) async throws -> (rig: Rig, id: String, episode: WiltedMacEpisode) {
        let rig = try await makeRig(
            [Spec(guid: "ep")], settings: settings ?? makeSettings(transcription: transcription),
            downloads: downloads, seed: seed)
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        if keeps {
            let outcome = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
            rig.model.podcastQueueIDs = outcome.queueIDs
            await rig.model.waitForCloudPreparationOperationsForTesting()
        }
        return (rig, id, episode)
    }

    private func row(_ rig: Rig, _ id: String) throws -> WiltedMacEpisode {
        try XCTUnwrap(rig.model.episodes.first { $0.id == id })
    }

    private func keptPolicy(_ route: PodcastKeptPreparationRoute) throws -> Data {
        try JSONEncoder().encode(PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: false, cloudLimitTakeover: route == .thisMac
        ).withKeptRoute(route))
    }

    func testMarkingAnEpisodeCompletedDiscardsItsGoogleRun() async throws {
        let (rig, id, episode) = try await rig()
        rig.model.finishEpisodes([episode])
        await rig.model.waitForPodcastOperations()
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.state, .cancelled)
        let discards = await rig.runner.leastRequests().filter { $0.object["operation"] as? String == "cloud-discard" }
        XCTAssertEqual(discards.count, 1)
    }

    func testPrepareRightAfterCancelGetsItsOwnRun() async throws {
        let (rig, id, _) = try await rig()
        let first = try await requirePreparationTicket(rig, id).cloudPreparationMark?.requestID
        rig.model.cancelEpisodePreparation(try row(rig, id))
        await rig.model.prepareKeptUndownloadedEpisode(try row(rig, id))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.state, .pending)
        XCTAssertNotNil(ticket.cloudPreparationMark)
        XCTAssertNotEqual(ticket.cloudPreparationMark?.requestID, first)
        XCTAssertTrue(rig.model.hasActiveCloudPreparation(id))
        XCTAssertEqual(rig.launcher.launchCount, 2)
    }

    func testHandOverDuringSkipWaitsForUndo() async throws {
        let (rig, id, _) = try await rig(downloads: true)
        let request = try await requirePreparationTicket(rig, id).cloudPreparationMark?.requestID
        rig.model.decideFeedEpisodes(.skip, episodes: [try row(rig, id)], offerUndo: true)
        await rig.model.waitForPodcastOperations()
        XCTAssertNotNil(rig.model.undoToast.current)
        await rig.model.cloudHandOver(episodeID: id, requestID: try XCTUnwrap(request), route: .uploadPath)
        let skipped = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(skipped.keptPreparationRoute, .uploadPath)
        XCTAssertNil(rig.model.podcastDownloadTasks[id], "a skipped episode must not download")
        XCTAssertEqual(rig.downloadCounter?.count, 0)
        rig.model.undoToast.undoCurrent()
        await rig.model.waitForPodcastOperations()
        try await eventually("the restored episode's download") { rig.downloadCounter?.count == 1 }
    }

    func testChoosingThisMacMovesARunThatNeverStarted() async throws {
        let worst = WiltedCloudPreparePricing.worstCaseUSD(statedAudioSeconds: 600, modelRequests: 1)
        let (rig, id, episode) = try await rig(
            settings: makeSettings().updatingCloudCaps(rollingUSD: worst + 0.02), downloads: true, keeps: false)
        _ = try await WiltedCloudSpendLedger(directory: rig.directory).reserve(
            episodeID: "other", duration: 7_200, caps: .defaults, now: clock.now)
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertEqual(
            rig.model.cloudPreparationRowStates[id],
            .preparing(stage: WiltedCloudPrepareStageText.waitingForLimit))
        await rig.model.selectTranscriptionModel(.parakeet)
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertNil(ticket.cloudPreparationMark)
        XCTAssertFalse(rig.model.hasActiveCloudPreparation(id))
        try await eventually("the download on this Mac") { rig.downloadCounter?.count == 1 }
        await rig.model.cloudPrepareTrackerStorage?.retryWaitingStarts()
        XCTAssertEqual(rig.launcher.launchCount, 0)
    }

    func testDownloadKeepsAWaitingSavedRoute() async throws {
        let (rig, id, _) = try await rig(downloads: true, keeps: false)
        let itemID = try ItemID(rawValue: id)
        let saved = try await rig.store.armPreparationTicket(
            episodeID: itemID, policySnapshot: try keptPolicy(.uploadPath), at: Timestamp(clock.now))
        XCTAssertNil(rig.model.preparationRequestSequences[id])
        rig.model.downloadEpisode(try row(rig, id), automatic: true)
        try await eventually("the download's place in line") {
            rig.model.preparationRequestSequences[id] == saved?.requestSequence
        }
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.keptPreparationRoute, .uploadPath)
    }

    func testDownloadReplacesAGoogleRunTheRowCouldNotShow() async throws {
        let (rig, id, _) = try await rig(downloads: true)
        // What an unreadable spending record leaves behind: a saved request and no row state.
        rig.model.cloudPreparationOpenRequestIDs[id] = nil
        rig.model.clearCloudPrepareRowState(for: id)
        rig.model.downloadEpisode(try row(rig, id))
        try await eventually("the unmarked ticket") {
            (try? await self.preparationTicket(rig, id))?.map { $0.cloudPreparationMark == nil } ?? false
        }
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let discards = await rig.runner.leastRequests().filter { $0.object["operation"] as? String == "cloud-discard" }
        XCTAssertEqual(discards.count, 1)
    }

    func testReloadShowsNoRunForATicketNobodyStarted() async throws {
        let (rig, id, _) = try await rig(keeps: false)
        _ = try await rig.store.armPreparationTicket(
            episodeID: try ItemID(rawValue: id),
            policySnapshot: try cloudKeepPolicyData(
                in: rig.directory, requestID: "77777777-aaaa-4bbb-8ccc-dddddddddddd"),
            at: Timestamp(clock.now))
        await rig.model.refreshCloudPreparationRowStates()
        XCTAssertNil(rig.model.cloudPreparationRowStates[id])
        XCTAssertFalse(rig.model.hasActiveCloudPreparation(id))
        // An owed launch resume runs as soon as the record can be read again.
        rig.model.cloudKeep.resumeIsOwed = true
        await rig.model.refreshCloudPreparationRowStates()
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertTrue(rig.model.hasActiveCloudPreparation(id))
        XCTAssertEqual(rig.launcher.launchCount, 1)
    }

    func testManualProcessingStillRunsAHandedOverEpisode() async throws {
        let (rig, id, _) = try await rig(settings: makeSettings(processing: .manual))
        let request = try await requirePreparationTicket(rig, id).cloudPreparationMark?.requestID
        await rig.model.cloudHandOver(episodeID: id, requestID: try XCTUnwrap(request), route: .thisMac)
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.keptPreparationRoute, .thisMac)
        let processing = try JSONDecoder().decode(
            WiltedAutomationProcessingPolicy.self, from: try XCTUnwrap(ticket.processingPolicy))
        XCTAssertEqual(processing, .immediate)
    }

    func testHandOverResumesOverAnOlderCancelledDownload() async throws {
        let at = clock.now
        let policy = try keptPolicy(.uploadPath)
        let (rig, _, _) = try await rig(downloads: true, keeps: false, seed: { store, ids in
            let id = try ItemID(rawValue: ids["ep"]!)
            _ = try await store.admitEpisode(
                EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .manual, decidedAt: Timestamp(at)),
                workTicketKinds: [], requestedAt: Timestamp(at))
            try await store.save(download: PodcastDownload(
                episodeID: id, status: .cancelled, updatedAt: Timestamp(at.addingTimeInterval(-60))))
            _ = try await store.armPreparationTicket(episodeID: id, policySnapshot: policy, at: Timestamp(at))
        })
        try await eventually("the handed-over download") { rig.downloadCounter?.count == 1 }
    }

    func testClosingStopsWatchingGoogle() async throws {
        let (rig, _, _) = try await rig()
        XCTAssertNotNil(rig.model.cloudPrepareTrackerStorage)
        await rig.model.close()
        XCTAssertNil(rig.model.cloudPrepareTrackerStorage)
        XCTAssertNil(rig.model.cloudPrepareWakeObserver)
    }

    func testChangingBackToThisMacNeverAsksAboutGemini() async throws {
        let (rig, _, _) = try await rig(.parakeet, keeps: false)
        let model = rig.model
        // Queued as the switch to Cloud lands, so it runs while that switch waits on the store.
        let back = expectation(description: "back to this Mac")
        withObservationTracking { _ = model.automationSettings } onChange: {
            Task { @MainActor in
                XCTAssertTrue(model.automationSettings.transcriptionModel.isCloud)
                await model.selectTranscriptionModel(.parakeet)
                back.fulfill()
            }
        }
        await model.selectTranscriptionModel(.cloud)
        await fulfillment(of: [back], timeout: 5)
        XCTAssertEqual(rig.model.automationSettings.transcriptionModel, .parakeet)
        XCTAssertFalse(rig.model.isPresentingGoogleAIConsent)
    }
}
