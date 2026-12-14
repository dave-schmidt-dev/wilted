import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedBackgroundRecoveryTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let store: LocalLibraryStore
        let episodeID: ItemID
        let now: Date
    }

    func testCommittedCurrentOutcomeWinsWhenPipelineThrewBeforeTerminalJournal() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let startedAt = Timestamp(fixture.now.addingTimeInterval(1))
        let (run, attempt) = try await runningAttempt(fixture, sequence: 8, startedAt: startedAt)
        let storedReady = try await fixture.store.readyRevision(for: fixture.episodeID)
        let ready = try XCTUnwrap(storedReady)
        let committedAt = Timestamp(startedAt.date.addingTimeInterval(2))
        let transcript = try Transcript(
            itemID: fixture.episodeID, revisionID: ready.revision.revisionID,
            availability: .available, text: "Committed synthetic preparation.", timing: .published,
            cues: [try TranscriptCue(startSeconds: 0, endSeconds: 0.5, text: "Committed synthetic preparation.")],
            updatedAt: committedAt
        )
        let outcome = PodcastPreparationOutcome(
            episodeID: fixture.episodeID, revisionID: ready.revision.revisionID,
            policyDigest: "fixture-policy", pipelineFingerprint: "fixture-pipeline",
            semanticVersion: "fixture", producedAt: committedAt
        )
        try await fixture.store.saveReadyRevision(
            ready.revision, mediaURL: ready.mediaURL, transcript: transcript, outcome: outcome
        )

        let recovered = try await WiltedMacModel.recoverBackgroundEpisode(run, stopped: false, in: fixture.store)
        XCTAssertEqual(recovered, .completed)
        let saved = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(saved?.state, .succeeded)
        XCTAssertEqual(saved?.attemptCount, attempt.attemptCount)
    }

    func testAmbiguousInterruptedAttemptBecomesTerminalAndExactStopCancels() async throws {
        let interruptedFixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: interruptedFixture.directory) }
        let startedAt = Timestamp(interruptedFixture.now.addingTimeInterval(1))
        let (interruptedRun, _) = try await runningAttempt(interruptedFixture, sequence: 9, startedAt: startedAt)
        let interruptedResult = try await WiltedMacModel.recoverBackgroundEpisode(
            interruptedRun, stopped: false, in: interruptedFixture.store
        )
        XCTAssertEqual(interruptedResult, .interrupted)
        let closed = try await interruptedFixture.store.workTicket(
            kind: .podcastPreparation, subjectID: interruptedFixture.episodeID.rawValue
        )
        XCTAssertEqual(closed?.state, .failed)
        XCTAssertEqual(closed?.attemptCount, 1)

        let stopFixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: stopFixture.directory) }
        let (stoppedRun, _) = try await runningAttempt(
            stopFixture, sequence: 10, startedAt: Timestamp(stopFixture.now.addingTimeInterval(1))
        )
        let stoppedResult = try await WiltedMacModel.recoverBackgroundEpisode(
            stoppedRun, stopped: true, in: stopFixture.store
        )
        XCTAssertEqual(stoppedResult, .stopped)
        let stoppedTicket = try await stopFixture.store.workTicket(
            kind: .podcastPreparation, subjectID: stopFixture.episodeID.rawValue
        )
        XCTAssertEqual(stoppedTicket?.state, .cancelled)
        XCTAssertEqual(stoppedTicket?.attemptCount, 1)
    }

    func testRecoveryHonorsExactStopWithIntactOrDamagedHistory() async throws {
        for damaged in [false, true] {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let (run, attempt) = try await runningAttempt(
                fixture, sequence: 12, startedAt: Timestamp(fixture.now.addingTimeInterval(1))
            )
            let first = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })
            try first.begin(run.event, episodeID: run.episodeID, sequence: run.sequence, attempt: run.attempt)
            first.progress("Preparing", for: run.event.id)
            XCTAssertTrue(try WiltedBackgroundHandoff.requestStop(runID: run.event.id, in: fixture.directory))
            first.releaseActivity()
            if damaged {
                let file = fixture.directory.appendingPathComponent("background-processing-history.json")
                try Data("malformed".utf8).write(to: file)
            }

            let reopened = WiltedBackgroundSession.foreground(directory: fixture.directory)
            try await reopened.reconcileInterruptedRun(in: fixture.store)
            try await reopened.reconcileInterruptedRun(in: fixture.store)
            let ticket = try await fixture.store.workTicket(
                kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
            )
            XCTAssertEqual(ticket?.state, .cancelled)
            XCTAssertEqual(ticket?.attemptCount, attempt.attemptCount)
            XCTAssertNil(reopened.activeRun())
            let rows = try reopened.history.load().filter { $0.id == run.event.id }
            XCTAssertEqual(rows.map(\.outcome), [.stopped])
            XCTAssertEqual(rows.first?.reason, .stoppedByUser)
        }
    }

    func testStopCancelsAnAttemptThatJustEnteredProviderOrStartupBackoff() async throws {
        for providerWait in [true, false] {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let now = Timestamp(fixture.now.addingTimeInterval(1))
            let (run, attempt) = try await runningAttempt(fixture, sequence: 13, startedAt: now)
            let id = fixture.episodeID.rawValue
            if providerWait {
                _ = try await fixture.store.deferRunningWorkTicket(
                    subjectID: id, requestSequence: attempt.requestSequence, attemptCount: attempt.attemptCount,
                    until: Timestamp(now.date.addingTimeInterval(90)), reason: .providerRateLimited, at: now
                )
            } else {
                _ = try await fixture.store.deferRunningWorkTicketForStartupInterruption(
                    subjectID: id, requestSequence: attempt.requestSequence, attemptCount: attempt.attemptCount, at: now
                )
            }
            let waiting = try await WiltedMacModel.recoverBackgroundEpisode(run, stopped: false, in: fixture.store)
            XCTAssertEqual(waiting, .waiting)
            let stopped = try await WiltedMacModel.recoverBackgroundEpisode(run, stopped: true, in: fixture.store)
            XCTAssertEqual(stopped, .stopped)
            let current = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: id)
            XCTAssertEqual(current?.state, .cancelled)
            XCTAssertEqual(current?.attemptCount, attempt.attemptCount)
        }
    }

    func testStaleRecoveryCannotMutateNewerAttempt() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let startedAt = Timestamp(fixture.now.addingTimeInterval(1))
        let (staleRun, _) = try await runningAttempt(fixture, sequence: 11, startedAt: startedAt)
        let newer = try await fixture.store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            requestSequence: 12, to: .pending, at: Timestamp(startedAt.date.addingTimeInterval(1))
        )

        let result = try await WiltedMacModel.recoverBackgroundEpisode(staleRun, stopped: true, in: fixture.store)
        XCTAssertEqual(result, .stopped)
        let current = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(current, newer)
        XCTAssertEqual(current?.state, .pending)
        XCTAssertEqual(current?.requestSequence, 12)
        XCTAssertEqual(current?.attemptCount, 0)
    }

    private func runningAttempt(
        _ fixture: Fixture, sequence: Int, startedAt: Timestamp
    ) async throws -> (WiltedBackgroundRun, PreparationAttemptIdentity) {
        let ticket = try await fixture.store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            requestSequence: sequence, to: .running, at: startedAt
        )
        let attempt = try PreparationAttemptIdentity(
            requestSequence: ticket.requestSequence, attemptCount: ticket.attemptCount
        )
        let event = WiltedBackgroundHistory.Event(
            kind: .episode, title: "Fixture episode", startedAt: startedAt.date,
            outcome: .running, afterQuit: true
        )
        return (
            WiltedBackgroundRun(
                event: event, episodeID: fixture.episodeID.rawValue,
                sequence: sequence, attempt: attempt.attemptCount
            ), attempt
        )
    }

    private func makeFixture() async throws -> Fixture {
        let directory = wiltedTemporaryDirectory("background-recovery")
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let now = Date(timeIntervalSince1970: 1_797_181_800)
        let timestamp = Timestamp(now)
        let feedURL = URL(string: "https://feeds.example.test/background-recovery.xml")!
        let enclosureURL = URL(string: "https://media.example.test/background-recovery.mp3")!
        let guid = "recovery-\(UUID().uuidString)"
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let episodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: guid, enclosureURL: enclosureURL
        )
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Fixture", createdAt: timestamp
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: timestamp))
        try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
            episodeID: episodeID, guid: guid, feedID: feedID, feedURL: feedURL,
            enclosureURL: enclosureURL, directory: directory, store: store, created: timestamp
        )
        return Fixture(directory: directory, store: store, episodeID: episodeID, now: now)
    }
}
