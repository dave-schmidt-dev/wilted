import Foundation
import Testing
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

@Suite("Cloud Keep tickets")
struct CloudKeepTicketTests {
    private static let firstID = "22222222-3333-4444-8555-666666666666"
    private static let secondID = "33333333-4444-4555-8666-777777777777"
    private static let now = Date(timeIntervalSince1970: 1_700_000_500)

    private struct Fixture {
        let root: URL
        let store: LocalLibraryStore
        let feedID: ItemID
        let episodeID: ItemID

        init() async throws {
            root = try PodcastPreparationPipelineTests.Fixture.temporaryDirectory()
            store = try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite"))
            _ = try PodcastPreparationPipelineTests.writeCloudConfig(in: root)
            let feedURL = try #require(URL(string: PodcastPreparationPipelineTests.Fixture.feedAddress))
            let enclosure = try #require(URL(string: "https://cdn.example.test/keep-ticket.mp3"))
            feedID = try ItemID.derivePodcastFeed(from: feedURL)
            episodeID = try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "keep-ticket-1", enclosureURL: enclosure)
            try await store.save(feed: PodcastFeed(
                itemID: feedID, canonicalURL: feedURL, title: "Keep Show",
                createdAt: Timestamp(CloudKeepTicketTests.now)))
            try await store.save(subscription: PodcastSubscription(
                feedID: feedID, subscribedAt: Timestamp(CloudKeepTicketTests.now)))
            try await store.save(episode: PodcastEpisode(
                itemID: episodeID, feedID: feedID, feedURL: feedURL, rssGUID: "keep-ticket-1",
                title: "Keep Episode", enclosureURL: enclosure, enclosureMediaType: "audio/mpeg",
                createdAt: Timestamp(CloudKeepTicketTests.now)))
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func policy(_ requestID: String = CloudKeepTicketTests.firstID) throws -> PodcastPreparationPolicySnapshot {
            let config = try #require(PodcastCloudTranscriptionConfig.load(
                from: root.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)))
            return PodcastPreparationPolicySnapshot(
                transcriptPolicy: .alwaysTranscribe, transcriptionModel: .cloud,
                cloudTranscription: config, removeAds: true
            ).withCloudRequest(PodcastCloudRequestMark(
                requestID: requestID, adFinding: .switchOff, spelling: .off))
        }

        func snapshot(_ requestID: String = CloudKeepTicketTests.firstID) throws -> Data {
            try JSONEncoder().encode(try policy(requestID))
        }

        func keepIntent(id: String = "keep-ticket-intent") throws -> LibraryIntent {
            try .decideNewEpisode(
                entryID: episodeID, decision: .keep, deviceID: "phone",
                createdAt: CloudKeepTicketTests.now, id: id)
        }
    }

    @Test func admitEpisodeWithCloudSnapshotWritesOnlyPreparationAndClearsTerminalDownload() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        _ = try await fixture.store.issueWorkTicket(
            kind: .podcastDownload, subjectID: fixture.episodeID.rawValue,
            requestedAt: Timestamp(CloudKeepTicketTests.now))
        _ = try await fixture.store.applyWorkTicketTransition(
            kind: .podcastDownload, subjectID: fixture.episodeID.rawValue,
            to: .failed, at: Timestamp(Self.now.addingTimeInterval(1)))

        let snapshot = try fixture.snapshot()
        let tickets = try await fixture.store.admitEpisode(
            EpisodeDecisionRecord(
                episodeID: fixture.episodeID, decision: .keep, source: .manual,
                decidedAt: Timestamp(CloudKeepTicketTests.now)),
            workTicketKinds: [.podcastDownload, .podcastPreparation],
            requestedAt: Timestamp(CloudKeepTicketTests.now), cloudPreparationSnapshot: snapshot)

        #expect(tickets.count == 1)
        let preparation = try #require(tickets.first)
        #expect(preparation.kind == .podcastPreparation)
        #expect(preparation.state == .pending)
        #expect(preparation.cloudPreparationMark?.requestID == CloudKeepTicketTests.firstID)
        let all = try await fixture.store.workTickets()
        #expect(!all.contains { $0.kind == .podcastDownload }, "a terminal download ticket is cleared")
        let queue = try await fixture.store.podcastQueueState()
        #expect(queue.episodeIDs == [fixture.episodeID])
    }

    @Test func keepBesideAWaitingDownloadStartsNoGoogleRun() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        _ = try await fixture.store.issueWorkTicket(
            kind: .podcastDownload, subjectID: fixture.episodeID.rawValue,
            requestedAt: Timestamp(CloudKeepTicketTests.now))
        _ = try await fixture.store.admitEpisode(
            EpisodeDecisionRecord(
                episodeID: fixture.episodeID, decision: .keep, source: .manual,
                decidedAt: Timestamp(CloudKeepTicketTests.now)),
            workTicketKinds: [], requestedAt: Timestamp(CloudKeepTicketTests.now),
            cloudPreparationSnapshot: try fixture.snapshot())
        let download = try #require(try await fixture.store.workTicket(
            kind: .podcastDownload, subjectID: fixture.episodeID.rawValue))
        #expect(download.state == .pending)
        #expect(try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue) == nil)
        #expect(try await fixture.store.podcastQueueState().episodeIDs == [fixture.episodeID])
    }

    @Test func commitNewEpisodeIntentWithCloudSnapshotWritesPreparationOnlyAndReplayDoesNotDuplicate() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let intent = try fixture.keepIntent()
        let snapshot = try fixture.snapshot()
        let committed = try await fixture.store.commitNewEpisodeIntent(
            intent, macCurrentlyProjectsNew: true, decidedAt: CloudKeepTicketTests.now,
            downloadAfterKeep: true, cloudPreparationSnapshot: snapshot)
        #expect(committed.outcome.isApplied)
        #expect(!committed.wasReplay)
        #expect(!committed.shouldStartDownload)
        let preparation = try #require(try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue))
        #expect(preparation.cloudPreparationMark?.requestID == CloudKeepTicketTests.firstID)
        #expect(try await fixture.store.workTicket(
            kind: .podcastDownload, subjectID: fixture.episodeID.rawValue) == nil)

        let replay = try await fixture.store.commitNewEpisodeIntent(
            intent, macCurrentlyProjectsNew: true, decidedAt: CloudKeepTicketTests.now,
            downloadAfterKeep: true, cloudPreparationSnapshot: snapshot)
        #expect(replay.wasReplay)
        #expect(!replay.shouldStartDownload)
        #expect(try await fixture.store.workTickets().filter { $0.kind == .podcastPreparation }.count == 1)
    }

    @Test func finishedTicketIsReadmittedWithNewIDAndClearedAttempts() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        _ = try await fixture.store.admitEpisode(
            EpisodeDecisionRecord(
                episodeID: fixture.episodeID, decision: .keep, source: .manual,
                decidedAt: Timestamp(CloudKeepTicketTests.now)),
            workTicketKinds: [], requestedAt: Timestamp(CloudKeepTicketTests.now),
            cloudPreparationSnapshot: try fixture.snapshot(CloudKeepTicketTests.firstID))
        let failed = try await fixture.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            to: .failed, failureKind: PodcastDownloadFailureKind.retryable.rawValue,
            lastFailureMessage: "failed", at: Timestamp(Self.now.addingTimeInterval(5)))
        let oldSequence = failed.requestSequence
        let oldAttempts = failed.attemptCount

        let tickets = try await fixture.store.admitEpisode(
            EpisodeDecisionRecord(
                episodeID: fixture.episodeID, decision: .keep, source: .manual,
                decidedAt: Timestamp(Self.now.addingTimeInterval(10))),
            workTicketKinds: [], requestedAt: Timestamp(Self.now.addingTimeInterval(10)),
            cloudPreparationSnapshot: try fixture.snapshot(CloudKeepTicketTests.secondID))
        let readmitted = try #require(tickets.first)
        #expect(readmitted.requestSequence > oldSequence)
        #expect(readmitted.attemptCount == 0, "old attempts were \(oldAttempts)")
        #expect(readmitted.state == .pending)
        #expect(readmitted.failureKind == nil)
        #expect(readmitted.lastFailureMessage == nil)
        #expect(readmitted.runID == nil)
        #expect(readmitted.cloudPreparationMark?.requestID == CloudKeepTicketTests.secondID)
    }

    @Test func pendingMarkedTicketKeepsItsRequestIDOnAnotherKeep() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        _ = try await fixture.store.admitEpisode(
            EpisodeDecisionRecord(
                episodeID: fixture.episodeID, decision: .keep, source: .manual,
                decidedAt: Timestamp(CloudKeepTicketTests.now)),
            workTicketKinds: [], requestedAt: Timestamp(CloudKeepTicketTests.now),
            cloudPreparationSnapshot: try fixture.snapshot(CloudKeepTicketTests.firstID))
        let before = try #require(try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue))
        let tickets = try await fixture.store.admitEpisode(
            EpisodeDecisionRecord(
                episodeID: fixture.episodeID, decision: .keep, source: .manual,
                decidedAt: Timestamp(Self.now.addingTimeInterval(10))),
            workTicketKinds: [], requestedAt: Timestamp(Self.now.addingTimeInterval(10)),
            cloudPreparationSnapshot: try fixture.snapshot(CloudKeepTicketTests.secondID))
        let after = try #require(tickets.first)
        #expect(after.requestSequence == before.requestSequence)
        #expect(after.cloudPreparationMark?.requestID == CloudKeepTicketTests.firstID)
    }

    @Test func cloudKeepSnapshotIsOptionalAndOldPathIsUnchanged() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let tickets = try await fixture.store.admitEpisode(
            EpisodeDecisionRecord(
                episodeID: fixture.episodeID, decision: .keep, source: .manual,
                decidedAt: Timestamp(CloudKeepTicketTests.now)),
            workTicketKinds: [.podcastDownload, .podcastPreparation],
            requestedAt: Timestamp(CloudKeepTicketTests.now))
        #expect(Set(tickets.map(\.kind)) == [.podcastDownload, .podcastPreparation])
        #expect(tickets.allSatisfy { $0.policySnapshot == nil })
    }

    @Test func reconcileLeavesPendingMarkedTicketUntouched() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let ticket = try await fixture.store.admitEpisode(
            EpisodeDecisionRecord(
                episodeID: fixture.episodeID, decision: .keep, source: .manual,
                decidedAt: Timestamp(CloudKeepTicketTests.now)),
            workTicketKinds: [], requestedAt: Timestamp(CloudKeepTicketTests.now),
            cloudPreparationSnapshot: try fixture.snapshot()).first
        let before = try #require(ticket)
        let reconciliation = try await fixture.store.reconcileWorkTickets(
            now: Timestamp(Self.now.addingTimeInterval(600)), sequenceFloor: 0, importedDeferrals: [])
        #expect(reconciliation.closedRunCount == 0)
        let after = try #require(try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue))
        #expect(after == before)
        #expect(after.state == .pending)
        #expect(after.attemptCount == 0)
    }

    @Test func armPreparationTicketReadmitsFinishedTicketAndKeepsPendingMark() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let first = try await fixture.store.armPreparationTicket(
            episodeID: fixture.episodeID, policySnapshot: try fixture.snapshot(
                CloudKeepTicketTests.firstID), at: Timestamp(CloudKeepTicketTests.now))
        _ = try await fixture.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            to: .cancelled, at: Timestamp(Self.now.addingTimeInterval(1)))
        let second = try await fixture.store.armPreparationTicket(
            episodeID: fixture.episodeID, policySnapshot: try fixture.snapshot(
                CloudKeepTicketTests.secondID), at: Timestamp(Self.now.addingTimeInterval(2)))
        let earlier = try #require(first)
        let later = try #require(second)
        #expect(later.requestSequence > earlier.requestSequence)
        #expect(later.state == .pending)
        #expect(later.cloudPreparationMark?.requestID == CloudKeepTicketTests.secondID)
    }

    @Test func keepNeverReplacesASavedHandOverWithANewRequest() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let handedOver = try JSONEncoder().encode(PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: true).withKeptRoute(.uploadPath))
        _ = try await fixture.store.armPreparationTicket(
            episodeID: fixture.episodeID, policySnapshot: handedOver,
            at: Timestamp(CloudKeepTicketTests.now))
        let again = try await fixture.store.armPreparationTicket(
            episodeID: fixture.episodeID, policySnapshot: try fixture.snapshot(),
            at: Timestamp(Self.now.addingTimeInterval(1)))
        #expect(again?.keptPreparationRoute == .uploadPath)
        #expect(again?.cloudPreparationMark == nil)
    }

    @Test func cloudRequestIsRefusedWhileADownloadIsWaiting() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        _ = try await fixture.store.issueWorkTicket(
            kind: .podcastDownload, subjectID: fixture.episodeID.rawValue,
            requestedAt: Timestamp(CloudKeepTicketTests.now))
        let refused = try await fixture.store.armPreparationTicket(
            episodeID: fixture.episodeID, policySnapshot: try fixture.snapshot(),
            at: Timestamp(CloudKeepTicketTests.now))
        #expect(refused == nil)
        #expect(try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue) == nil)
    }

    @Test func handOverNeverRevivesACancelledOrNewerRequest() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let local = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: true).withKeptRoute(.thisMac)
        let armed = try #require(try await fixture.store.armPreparationTicket(
            episodeID: fixture.episodeID, policySnapshot: try fixture.snapshot(CloudKeepTicketTests.firstID),
            at: Timestamp(CloudKeepTicketTests.now)))
        let later = Timestamp(Self.now.addingTimeInterval(1))
        let wrong = try await fixture.store.replaceCloudRequest(
            episodeID: fixture.episodeID, requestID: CloudKeepTicketTests.secondID, with: local,
            processingPolicy: nil, requestSequence: armed.requestSequence + 1, at: later)
        #expect(wrong == nil)
        _ = try await fixture.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue, to: .cancelled, at: later)
        let cancelled = try await fixture.store.replaceCloudRequest(
            episodeID: fixture.episodeID, requestID: CloudKeepTicketTests.firstID, with: local,
            processingPolicy: nil, requestSequence: armed.requestSequence + 1, at: later)
        #expect(cancelled == nil)
        _ = try await fixture.store.armPreparationTicket(
            episodeID: fixture.episodeID, policySnapshot: try fixture.snapshot(CloudKeepTicketTests.secondID),
            at: later)
        let replaced = try #require(try await fixture.store.replaceCloudRequest(
            episodeID: fixture.episodeID, requestID: CloudKeepTicketTests.secondID, with: local,
            processingPolicy: nil, requestSequence: armed.requestSequence + 5, at: later))
        #expect(replaced.state == .pending)
        #expect(replaced.keptPreparationRoute == .thisMac)
        #expect(replaced.cloudPreparationMark == nil)
    }

    @Test func keptRouteSurvivesARunResolutionAndIsAbsentByDefault() throws {
        let plain = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let encodedPlain = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        #expect(!encodedPlain.contains("keptRoute"))
        let saved = plain.withKeptRoute(.limitTakeover).resolvedForRun(
            transcriptionModel: .parakeet, precision: .sixteenBit, cloudTranscription: nil)
        let decoded = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: JSONEncoder().encode(saved))
        #expect(decoded.keptRoute == .limitTakeover)
    }
}
