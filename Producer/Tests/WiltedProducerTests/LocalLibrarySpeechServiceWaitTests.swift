import Foundation
import SwiftData
import Testing
import WiltedDomain
@testable import WiltedProducer

/// The worker's budget-exhaustion answer, or the probe's, as a fake runner.
private struct SpeechWaitRunner: PodcastPipelineRunning {
    let reply: @Sendable (Data) throws -> Data
    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        try reply(request)
    }

    static let exhausted = SpeechWaitRunner { _ in
        throw PodcastPreparationError.workerFailed(
            code: PodcastPreparationError.speechServiceWaitingCode,
            message: "The speech service did not recover within 30 minutes")
    }
}

/// W-INV-056: the speech service staying down parks a preparation, never fails it.
@Suite struct LocalLibrarySpeechServiceWaitTests {
    private let origin = Date(timeIntervalSince1970: 1_700_000_200)
    private let policy = PodcastPreparationPolicySnapshot(transcriptPolicy: .alwaysTranscribe, removeAds: false)

    private func runWaiting(
        _ fixture: PodcastPreparationPipelineTests.Fixture, sequence: Int = 1, replacing: Bool = false
    ) async throws -> (attempt: PreparationAttemptIdentity, error: PodcastPreparationError) {
        let running = try await fixture.store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue, requestSequence: sequence,
            to: .running, at: Timestamp(origin))
        let attempt = try PreparationAttemptIdentity(requestSequence: sequence, attemptCount: running.attemptCount)
        do {
            _ = try await fixture.pipeline(SpeechWaitRunner.exhausted, now: { origin }).prepare(
                episodeID: fixture.episodeID, policy: policy, attempt: attempt, replacesReadyAudio: replacing)
            Issue.record("a speech wait must not succeed")
            throw PodcastPreparationError.cancelled
        } catch let error as PodcastPreparationError {
            return (attempt, error)
        }
    }

    @Test func exhaustionParksWithoutAFailedJournalRowOrLabellerAccounting() async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture(labelled: true)
        defer { fixture.remove() }
        let (attempt, error) = try await runWaiting(fixture)
        #expect(error == .speechServiceWaiting)

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        #expect(!entries.contains { $0.status.terminal }, "no terminal row, so no failed row")
        let parked = try #require(try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue))
        #expect(parked.state == .deferred)
        #expect(parked.failureKind == "speech-service-waiting")
        #expect(parked.isSpeechServiceWaiting)
        #expect(parked.attemptCount == attempt.attemptCount)
        #expect(parked.serviceWaitCount == 1)
        #expect(parked.deferralCount == nil)
        #expect(parked.firstDeferredAt == nil)
        #expect(parked.nextEligibleAt == Timestamp(origin.addingTimeInterval(5 * 60)))
        #expect(LabellingWait(parked) == nil, "never read as a labeller wait")
        #expect((fixture.sender?.requestCount ?? 0) == 0)
        #expect((fixture.labelling?.counter.count ?? 0) == 0)
    }

    @Test func aStaleAttemptCannotParkTheTicket() async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture()
        defer { fixture.remove() }
        let (attempt, _) = try await runWaiting(fixture)
        let late = try await fixture.store.parkRunningWorkTicketForSpeechService(
            subjectID: fixture.episodeID.rawValue, requestSequence: attempt.requestSequence,
            attemptCount: attempt.attemptCount, at: Timestamp(origin))
        #expect(late == nil, "a ticket that is no longer running is left alone")
        let wrongAttempt = try await fixture.store.parkRunningWorkTicketForSpeechService(
            subjectID: fixture.episodeID.rawValue, requestSequence: 1, attemptCount: 99, at: Timestamp(origin))
        #expect(wrongAttempt == nil)
    }

    @Test func threeWaitsNeverFailTheTicketOnTheCapAndAttemptsStayMonotonic() async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture()
        defer { fixture.remove() }
        let id = fixture.episodeID.rawValue
        var attempts: [Int] = []
        for round in 1...3 {
            if round == 1 {
                _ = try await fixture.store.readmitWorkTicket(
                    kind: .podcastPreparation, subjectID: id, requestSequence: 1, to: .running, at: Timestamp(origin))
            } else {
                let resumed = try #require(try await fixture.store.resumeSpeechServiceWaitingWorkTicket(
                    subjectID: id, requestSequence: 1, at: Timestamp(origin)))
                #expect(resumed.failureKind == nil && resumed.nextEligibleAt == nil && resumed.state == .deferred)
                _ = try await fixture.store.applyWorkTicketTransition(
                    kind: .podcastPreparation, subjectID: id, requestSequence: 1, to: .running, at: Timestamp(origin))
            }
            let running = try #require(try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: id))
            let parked = try #require(try await fixture.store.parkRunningWorkTicketForSpeechService(
                subjectID: id, requestSequence: 1, attemptCount: running.attemptCount, at: Timestamp(origin)))
            attempts.append(parked.attemptCount)
            #expect(parked.serviceWaitCount == round)
        }
        #expect(attempts == [1, 2, 3], "every resume spends a new attempt")
        // A fourth run is still admitted: attempts minus waits is 0 failures.
        let ticket = try #require(try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: id))
        #expect(ticket.cappedAttemptCount == 0)

        // Relaunch with a run left open on top of the three waits: one failure is not exhaustion.
        _ = try await fixture.store.resumeSpeechServiceWaitingWorkTicket(subjectID: id, requestSequence: 1, at: Timestamp(origin))
        _ = try await fixture.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: id, requestSequence: 1, to: .running, at: Timestamp(origin))
        let reconciliation = try await fixture.store.reconcileWorkTickets(
            now: Timestamp(origin), sequenceFloor: 0, importedDeferrals: [])
        #expect(reconciliation.closedRunCount == 1)
        let reopened = try #require(try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: id))
        #expect(reopened.state == .pending, "4 attempts minus 3 waits is under the cap: retried, not failed")
    }

    @Test func reconcileAfterARelaunchKeepsTheTicketParked() async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture()
        defer { fixture.remove() }
        _ = try await runWaiting(fixture)
        let before = try #require(try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue))
        let relaunched = try LocalLibraryStore(url: fixture.root.appendingPathComponent("library.sqlite"))
        try await relaunched.reconcileWorkTickets(
            now: Timestamp(origin.addingTimeInterval(3_600)), sequenceFloor: 0, importedDeferrals: [])
        let after = try #require(try await relaunched.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue))
        #expect(after == before)
        #expect(try await relaunched.speechServiceWaitingWorkTickets().map(\.subjectID) == [before.subjectID])
    }

    @Test func aStrayPendingWriteDoesNotUnparkAndReadmissionResetsTheWaitCount() async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture()
        defer { fixture.remove() }
        let id = fixture.episodeID.rawValue
        _ = try await runWaiting(fixture)
        let stray = try await fixture.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: id, requestSequence: 1, to: .pending, at: Timestamp(origin))
        #expect(stray.state == .deferred && stray.isSpeechServiceWaiting)
        let again = try await fixture.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: id, requestSequence: 1, to: .cancelled,
            failureKind: "speech-service-waiting", at: Timestamp(origin))
        #expect(again.state == .cancelled && !again.isSpeechServiceWaiting)
        let fresh = try await fixture.store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: id, requestSequence: 2, to: .pending, at: Timestamp(origin))
        #expect(fresh.serviceWaitCount == 0 && fresh.failureKind == nil && fresh.attemptCount == 0)
    }

    @Test func prepareAgainNeverParksAndWritesNoFailedRow() async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture()
        defer { fixture.remove() }
        let (_, error) = try await runWaiting(fixture, replacing: true)
        #expect(error == .speechServiceWaiting)
        let entries = try await fixture.store.preparationJournal(
            for: PodcastPreparationPipeline.requestID(for: fixture.episodeID))
        let terminal = try #require(entries.last { $0.status.terminal })
        #expect(terminal.status.stage == .cancelled, "cancelled, not failed")
        let ticket = try #require(try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue))
        #expect(ticket.state == .running && ticket.serviceWaitCount == 0, "the run was never parked")
        #expect(try await fixture.store.readyRevision(for: fixture.episodeID) != nil, "Ready audio is kept")
    }

    @Test func theProbeReadsTheWorkersAnswer() async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture()
        defer { fixture.remove() }
        func probe(_ runner: SpeechWaitRunner) async -> Bool {
            await fixture.pipeline(runner, now: { origin }).probeSpeechService()
        }
        let up = SpeechWaitRunner { request in
            let object = try JSONSerialization.jsonObject(with: request) as? [String: String]
            #expect(object?["operation"] == "speech-probe")
            return Data(#"{"ok":true,"operation":"speech-probe","speech":"ok"}"#.utf8)
        }
        #expect(await probe(up))
        #expect(!(await probe(SpeechWaitRunner { _ in Data(#"{"ok":true,"speech":"unavailable"}"#.utf8) })))
        #expect(!(await probe(SpeechWaitRunner { _ in Data("not json".utf8) })))
        #expect(!(await probe(SpeechWaitRunner { _ in throw PodcastPreparationError.workerTimedOut })))
    }
}

/// The V24 column is lightweight: a V23 store opens with a zero count.
@Suite struct LocalLibraryV24MigrationTests {
    @Test func aV23StoreOpensUnderV24WithAZeroServiceWaitCount() async throws {
        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-v24-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("library.sqlite")
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        try autoreleasepool {
            let schema = Schema(versionedSchema: LocalLibrarySchemaV23.self)
            let container = try ModelContainer(for: schema, configurations: [
                ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none),
            ])
            let context = ModelContext(container)
            context.insert(LocalLibrarySchemaV14Models.LifetimeStatisticsTrackingRecord(startedAt: origin, schemaVersion: 23))
            context.insert(LocalLibrarySchemaV14Models.LifetimeStatisticsSummaryRecord(state: .ready, updatedAt: origin))
            context.insert(LocalLibrarySchemaV22Models.WorkTicketRecord(WorkTicket(
                kind: .podcastPreparation, subjectID: "retained-ticket", requestSequence: 4, state: .deferred,
                attemptCount: 2, requestedAt: Timestamp(origin), updatedAt: Timestamp(origin), deferralCount: 1)))
            try context.save()
        }
        #expect(try LocalLibraryStore.diskSchemaVersion(at: url) == .known(23))
        let store = try LocalLibraryStore(url: url)
        #expect(await store.schemaVersion == .v24)
        #expect(try LocalLibraryStore.diskSchemaVersion(at: url) == .known(24))
        let ticket = try #require(try await store.workTicket(kind: .podcastPreparation, subjectID: "retained-ticket"))
        #expect(ticket.serviceWaitCount == 0)
        #expect(ticket.attemptCount == 2 && ticket.deferralCount == 1 && ticket.requestSequence == 4)
    }
}
