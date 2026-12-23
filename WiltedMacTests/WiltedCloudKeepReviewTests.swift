import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

/// Holds one worker answer back until the test lets it go.
private actor CloudKeepLatch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// Rules found while reviewing how Keep connects to Google.
extension WiltedCloudKeepTests {
    private func startedRig(downloads: Bool = false) async throws -> (rig: Rig, id: String, episode: WiltedMacEpisode) {
        let rig = try await makeRig([Spec(guid: "ep")], downloads: downloads)
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        return (rig, id, episode)
    }

    func testUndoOfShowRulesTakesBackADownloadOnlyKeep() async throws {
        let rig = try await makeRig(
            [Spec(guid: "ep")], settings: makeSettings(transcription: .parakeet),
            feedPolicy: FeedAutomationPolicy(autoKeep: .on, autoDownload: .on, autoPrepare: .off))
        addTeardownBlock { [model = rig.model] in await model.close() }
        let result = try await rig.model.applyFeedRules(
            feedID: rig.feedID.rawValue,
            rules: EpisodeMatchRules(rules: [
                EpisodeMatchRule(field: .title, includePattern: "Episode", action: .keep)
            ]),
            progress: { _, _ in })
        let undo = try XCTUnwrap(result.undo)
        XCTAssertEqual(undo.issued, [try ItemID(rawValue: rig.ids["ep"]!)])
    }

    func testKeepDuringASlowDiscardKeepsItsOwnRequest() async throws {
        let (rig, id, episode) = try await startedRig()
        let first = try await requirePreparationTicket(rig, id).cloudPreparationMark?.requestID
        let latch = CloudKeepLatch()
        let runner = rig.runner
        rig.model.cloudPrepareAskWorkerOverride = { data in
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if object?["operation"] as? String == "cloud-discard" { await latch.wait() }
            return try await runner.handle(data)
        }
        // Returns although Google has not answered the discard yet.
        await rig.model.withdrawPreparationRequestAwaiting(for: id)
        let withdrawn = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(withdrawn.state, .cancelled)
        _ = try await rig.model.commitManualKeep(
            [episode], store: rig.store, at: Timestamp(clock.now.addingTimeInterval(1)))
        await latch.open()
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let again = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(again.state, .pending)
        XCTAssertNotNil(again.cloudPreparationMark)
        XCTAssertNotEqual(again.cloudPreparationMark?.requestID, first)
        XCTAssertEqual(rig.launcher.launchCount, 2)
    }

    func testSecondKeepOnThisMacDuringARunAddsNoDownload() async throws {
        let (rig, id, episode) = try await startedRig(downloads: true)
        let before = try await requirePreparationTicket(rig, id)
        rig.model.setAutomationSettings(makeSettings(transcription: .parakeet))
        let outcome = try await rig.model.commitManualKeep(
            [episode], store: rig.store, at: Timestamp(clock.now.addingTimeInterval(1)))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertTrue(outcome.downloads.isEmpty)
        let download = try await rig.store.workTicket(kind: .podcastDownload, subjectID: id)
        XCTAssertNil(download)
        let after = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(after.cloudPreparationMark?.requestID, before.cloudPreparationMark?.requestID)
        XCTAssertEqual(rig.launcher.launchCount, 1)
    }

    func testOldGoogleFailureDoesNotCoverNewerWork() async throws {
        let (rig, id, _) = try await startedRig()
        let mark = try await requirePreparationTicket(rig, id).cloudPreparationMark
        await rig.model.cloudReport(
            episodeID: id, requestID: try XCTUnwrap(mark?.requestID), state: .failed(code: "ai-unavailable"))
        XCTAssertFalse(rig.model.hasActiveCloudPreparation(id))
        await rig.model.refreshCloudPreparationRowStates()
        XCTAssertNotNil(rig.model.cloudPreparationRowStates[id], "a failure stays until newer work replaces it")
        _ = try await rig.store.armPreparationTicket(
            episodeID: try ItemID(rawValue: id),
            policySnapshot: try JSONEncoder().encode(PodcastPreparationPolicySnapshot(
                transcriptPolicy: .bestAvailable, removeAds: false).withKeptRoute(.local)),
            at: Timestamp(clock.now))
        await rig.model.refreshCloudPreparationRowStates()
        XCTAssertNil(rig.model.cloudPreparationRowStates[id])
    }

    func testCancelledRunLeavesNoRowStateBehind() async throws {
        let (rig, id, episode) = try await startedRig()
        rig.model.cancelEpisodePreparation(episode)
        await rig.model.waitForCloudPreparationOperationsForTesting()
        await rig.model.refreshCloudPreparationRowStates()
        XCTAssertNil(rig.model.cloudPreparationRowStates[id])
        XCTAssertEqual(rig.model.episodes.first { $0.id == id }?.preparationState, .notPrepared)
    }

    func testCancelledQuitWatchesTheRunAgain() async throws {
        let (rig, id, _) = try await startedRig()
        rig.model.stopAdmittingWorkForTermination()
        await rig.model.cancelCloudPreparationsForTermination()
        XCTAssertNil(rig.model.cloudPrepareTrackerStorage)
        rig.model.resumeAdmittingWorkAfterCancelledTermination()
        rig.model.stopAutomationTicker()
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertNotNil(rig.model.cloudPrepareTrackerStorage)
        XCTAssertEqual(rig.launcher.launchCount, 1, "watched again, never started again")
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.state, .pending)
    }

    func testPrepareWithoutGoogleSetupSaysSoAndStartsNothing() async throws {
        let at = Timestamp(clock.now)
        let rig = try await makeRig([Spec(guid: "ep")], downloads: true, seed: { store, ids in
            _ = try await store.admitEpisode(
                EpisodeDecisionRecord(
                    episodeID: try ItemID(rawValue: ids["ep"]!), decision: .keep, source: .manual, decidedAt: at),
                workTicketKinds: [], requestedAt: at)
        })
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        try FileManager.default.removeItem(
            at: rig.directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName))
        await rig.model.prepareKeptUndownloadedEpisode(
            try XCTUnwrap(rig.model.episodes.first { $0.id == rig.ids["ep"]! }))
        XCTAssertTrue(rig.model.podcastOperationMessage?.hasPrefix("Google Cloud is not set up.") == true)
        XCTAssertEqual(rig.launcher.launchCount, 0)
        XCTAssertEqual(rig.downloadCounter?.count, 0)
    }
}
