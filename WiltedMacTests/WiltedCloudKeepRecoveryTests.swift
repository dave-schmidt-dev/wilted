import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

/// The rules where a mistake costs money or loses an episode: saved hand-overs,
/// late answers, unreadable records, other starters and discards.
extension WiltedCloudKeepTests {
    nonisolated private static let seededID = "99999999-aaaa-4bbb-8ccc-dddddddddddd"

    private func track(_ rig: Rig) {
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
    }

    private func settle(_ model: WiltedMacModel) async {
        await model.waitForCloudPreparationOperationsForTesting()
        await model.waitForPodcastOperations()
        await model.waitForPodcastPreparationOperationsForTesting()
        await model.waitForCloudPreparationOperationsForTesting()
    }

    private func localRequests(_ runner: CloudKeepRunner) async -> [CloudKeepRecorded] {
        await runner.leastRequests().filter {
            $0.object["operation"] == nil && $0.object["audioPath"] != nil
        }
    }

    /// A kept episode whose ticket was written before a quit, with `snapshot`.
    private func seedKept(
        _ guid: String, snapshot: @escaping @Sendable (URL) throws -> Data
    ) -> @Sendable (LocalLibraryStore, [String: String]) async throws -> Void {
        let at = Timestamp(clock.now)
        return { store, ids in
            let id = try ItemID(rawValue: ids[guid]!)
            _ = try await store.admitEpisode(
                EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .manual, decidedAt: at),
                workTicketKinds: [], requestedAt: at,
                cloudPreparationSnapshot: try snapshot(store.mediaDirectory.deletingLastPathComponent()))
        }
    }

    private func seedMarked(_ guid: String = "ep")
        -> @Sendable (LocalLibraryStore, [String: String]) async throws -> Void {
        seedKept(guid) { try cloudKeepPolicyData(in: $0, requestID: Self.seededID) }
    }

    private func handedOverSnapshot() -> @Sendable (URL) throws -> Data {
        { _ in
            try JSONEncoder().encode(PodcastPreparationPolicySnapshot(
                transcriptPolicy: .bestAvailable, removeAds: false, cloudLimitTakeover: true
            ).withKeptRoute(.thisMac))
        }
    }

    func testSavedHandOverSurvivesQuitBeforeItsDownload() async throws {
        let runner = CloudKeepRunner(digest: digest)
        let rig = try await makeRig(
            [Spec(guid: "ep")], runner: runner, downloads: true,
            seed: seedKept("ep", snapshot: handedOverSnapshot()))
        track(rig)
        await settle(rig.model)
        XCTAssertEqual(rig.downloadCounter?.count, 1)
        let local = await localRequests(runner)
        XCTAssertEqual(local.count, 1)
        XCTAssertNil(local.first?.object["cloudTranscript"], "a handed-over episode stays on this Mac")
        XCTAssertEqual(rig.launcher.launchCount, 0)
    }

    func testRepeatedKeepOfHandedOverEpisodeNeverReturnsToGoogle() async throws {
        let rig = try await makeRig(
            [Spec(guid: "ep")], seed: seedKept("ep", snapshot: handedOverSnapshot()))
        track(rig)
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        XCTAssertEqual(rig.launcher.launchCount, 0)
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.keptPreparationRoute, .thisMac)
        XCTAssertNil(ticket.cloudPreparationMark)
    }

    func testNoLocalStarterPicksUpAMarkedTicket() async throws {
        let runner = CloudKeepRunner(digest: digest)
        let rig = try await makeRig(
            [Spec(guid: "ep", downloaded: true)], runner: runner, seed: seedMarked())
        track(rig)
        let id = rig.ids["ep"]!
        await settle(rig.model)
        rig.model.startEligibleAutomaticPreparations()
        rig.model.scheduleNonOffPeakPreparationRetry(
            subjectID: id, requestSequence: 1, notBefore: .distantPast)
        await settle(rig.model)
        XCTAssertNil(rig.model.preparationRequestSequences[id])
        XCTAssertFalse(rig.model.deferredAutomaticPreparations.contains { $0.episodeID == id })
        let local = await localRequests(runner)
        XCTAssertTrue(local.isEmpty)
        XCTAssertEqual(rig.launcher.launchCount, 1)
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.state, .pending)
        XCTAssertEqual(ticket.attemptCount, 0)
    }

    func testAfterQuitHelperSkipsMarkedTickets() async throws {
        // Closed while the app launches, open at the time the helper is asked.
        let hour = Calendar.current.component(.hour, from: Date().addingTimeInterval(6 * 3600))
        // After both tickets were written, by the test clock or the real one.
        let inside = max(Date(), clock.now).addingTimeInterval(48 * 3600)
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try XCTUnwrap(WiltedAutomationLocalTime(hour: hour, minute: 0)),
            end: try XCTUnwrap(WiltedAutomationLocalTime(hour: (hour + 1) % 24, minute: 0))))
        let processing = WiltedAutomationProcessingPolicy.offPeak(window)
        let at = Timestamp(clock.now)
        let requestID = Self.seededID
        let processingData = try JSONEncoder().encode(processing)
        let rig = try await makeRig(
            [Spec(guid: "google", downloaded: true), Spec(guid: "mac", downloaded: true)],
            settings: makeSettings(processing: processing),
            seed: { store, ids in
                // A marked ticket that also carries a window, so only its mark excludes it.
                let google = try ItemID(rawValue: ids["google"]!)
                _ = try await store.admitEpisode(
                    EpisodeDecisionRecord(episodeID: google, decision: .keep, source: .manual, decidedAt: at),
                    workTicketKinds: [], requestedAt: at)
                _ = try await store.armPreparationTicket(
                    episodeID: google,
                    policySnapshot: try cloudKeepPolicyData(
                        in: store.mediaDirectory.deletingLastPathComponent(), requestID: requestID),
                    processingPolicy: processingData, at: at)
                let id = try ItemID(rawValue: ids["mac"]!)
                _ = try await store.admitEpisode(
                    EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .manual, decidedAt: at),
                    workTicketKinds: [], requestedAt: at)
                _ = try await store.issueWorkTicket(
                    kind: .podcastPreparation, subjectID: id.rawValue,
                    policySnapshot: try JSONEncoder().encode(PodcastPreparationPolicySnapshot(
                        transcriptPolicy: .bestAvailable, removeAds: false, cloudLimitTakeover: true)),
                    processingPolicy: try JSONEncoder().encode(processing), requestedAt: at)
            })
        track(rig)
        await settle(rig.model)
        let now = try XCTUnwrap(Calendar.current.date(
            bySettingHour: hour, minute: 30, second: 0, of: inside))
        let opening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(for: window, at: now))
        let candidates = try await rig.model.savedOffPeakPreparationCandidates(
            in: rig.store, opening: opening, window: window,
            session: WiltedBackgroundSession(directory: rig.directory, enabled: { true }),
            now: now, members: nil)
        XCTAssertEqual(candidates.map(\.ticket.subjectID), [rig.ids["mac"]!])
    }

    func testLateAnswerForAnotherRequestChangesNothing() async throws {
        let rig = try await makeRig([Spec(guid: "ep")], downloads: true)
        track(rig)
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let before = try await requirePreparationTicket(rig, id)
        let row = rig.model.episodes.first { $0.id == id }?.preparationState
        for state: WiltedCloudPrepareState in [.failed(code: "refused"), .discarded, .ready] {
            await rig.model.cloudReport(episodeID: id, requestID: Self.seededID, state: state)
        }
        await rig.model.cloudHandOver(episodeID: id, requestID: Self.seededID, route: .uploadPath)
        await settle(rig.model)
        let after = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(after, before)
        XCTAssertEqual(rig.model.episodes.first { $0.id == id }?.preparationState, row)
        XCTAssertEqual(rig.downloadCounter?.count, 0)
    }

    func testUnreadableSpendingRecordStartsNothingAndKeepsTheRequest() async throws {
        let seed = seedMarked()
        // On this Mac is the costly case: reading "no run" would start a second one here.
        let rig = try await makeRig(
            [Spec(guid: "ep")], settings: makeSettings(transcription: .parakeet), downloads: true,
            seed: { store, ids in
            try await seed(store, ids)
            try Data("not a ledger\n".utf8).write(to: store.mediaDirectory.deletingLastPathComponent()
                .appendingPathComponent(WiltedCloudSpendLedger.fileName))
        })
        track(rig)
        await settle(rig.model)
        XCTAssertEqual(rig.launcher.launchCount, 0)
        XCTAssertEqual(rig.downloadCounter?.count, 0)
        let ticket = try await requirePreparationTicket(rig, rig.ids["ep"]!)
        XCTAssertEqual(ticket.state, .pending)
        XCTAssertEqual(ticket.cloudPreparationMark?.requestID, Self.seededID)
    }

    func testCancelDiscardsMarkedRunAndKeepsPrepareAvailable() async throws {
        let rig = try await makeRig([Spec(guid: "ep")], downloads: true)
        addTeardownBlock { [model = rig.model] in
            await model.cloudPrepareTrackerStorage?.stop()
            await model.close()
        }
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let before = try await requirePreparationTicket(rig, id)
        rig.model.downloadEpisode(episode)
        XCTAssertEqual(rig.model.podcastOperationMessage, "Google is preparing this episode.")
        XCTAssertEqual(rig.downloadCounter?.count, 0)
        rig.model.cancelEpisodePreparation(episode)
        XCTAssertEqual(rig.model.episodes.first { $0.id == id }?.preparationState, .notPrepared)
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let cancelled = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(cancelled.state, .cancelled)
        let requests = await rig.runner.leastRequests()
        XCTAssertTrue(requests.contains { $0.object["operation"] as? String == "cloud-discard" },
                      "Cancel discards the Google run")
        let keptDecision = try await rig.store.episodeDecision(for: ItemID(rawValue: id))
        XCTAssertEqual(keptDecision?.decision, .keep)
        let queued = try await rig.store.podcastQueueState().episodeIDs
        let cancelledItemID = try ItemID(rawValue: id)
        XCTAssertTrue(queued.contains(cancelledItemID))
        let cancelledID = before.cloudPreparationMark?.requestID
        await rig.model.prepareKeptUndownloadedEpisode(try XCTUnwrap(rig.model.episodes.first { $0.id == id }))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let again = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(again.state, .pending)
        XCTAssertNotEqual(again.cloudPreparationMark?.requestID, cancelledID)
    }

    func testUnsubscribeDiscardsTheStartedRun() async throws {
        let runner = CloudKeepRunner(digest: digest)
        let rig = try await makeRig([Spec(guid: "ep")], runner: runner)
        track(rig)
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let subscription = try XCTUnwrap(rig.model.subscriptions.first)
        _ = try await rig.model.commitUnsubscribe(subscription)
        await settle(rig.model)
        let requests = await runner.leastRequests()
        XCTAssertTrue(requests.contains { $0.object["operation"] as? String == "cloud-discard" })
    }

    func testPrepareAfterCancelStartsOneNewRequest() async throws {
        let rig = try await makeRig([Spec(guid: "ep")])
        track(rig)
        let id = rig.ids["ep"]!
        let episode = try XCTUnwrap(rig.model.episodes.first { $0.id == id })
        _ = try await rig.model.commitManualKeep([episode], store: rig.store, at: Timestamp(clock.now))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let first = try await requirePreparationTicket(rig, id).cloudPreparationMark?.requestID
        rig.model.cancelEpisodePreparation(episode)
        await rig.model.waitForCloudPreparationOperationsForTesting()
        await rig.model.refreshPodcastQueueState()
        rig.model.prepareEpisode(try XCTUnwrap(rig.model.episodes.first { $0.id == id }))
        await rig.model.waitForCloudPreparationOperationsForTesting()
        let ticket = try await requirePreparationTicket(rig, id)
        XCTAssertEqual(ticket.state, .pending)
        XCTAssertNotNil(ticket.cloudPreparationMark)
        XCTAssertNotEqual(ticket.cloudPreparationMark?.requestID, first)
    }

    func testPrepareOnAKeptEpisodeWithOnThisMacDownloadsThenPreparesHere() async throws {
        let runner = CloudKeepRunner(digest: digest)
        let at = Timestamp(clock.now)
        let rig = try await makeRig(
            [Spec(guid: "ep")], settings: makeSettings(transcription: .parakeet), runner: runner,
            downloads: true, seed: { store, ids in
                _ = try await store.admitEpisode(
                    EpisodeDecisionRecord(
                        episodeID: try ItemID(rawValue: ids["ep"]!), decision: .keep, source: .manual,
                        decidedAt: at),
                    workTicketKinds: [], requestedAt: at)
            })
        track(rig)
        let id = rig.ids["ep"]!
        rig.model.prepareEpisode(try XCTUnwrap(rig.model.episodes.first { $0.id == id }))
        await settle(rig.model)
        XCTAssertEqual(rig.downloadCounter?.count, 1)
        let local = await localRequests(runner)
        XCTAssertEqual(local.count, 1)
        XCTAssertNil(local.first?.object["cloudTranscript"])
        XCTAssertEqual(rig.launcher.launchCount, 0)
    }
}
