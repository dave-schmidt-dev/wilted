import Foundation
import XCTest
import WiltedDomain
@testable import WiltedProducer

final class BackgroundWorkTicketTests: XCTestCase {
    func testClaimChecksExpectedAttemptBeforeIncrementingAndRejectsDuplicatePass() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let ticket = try await fixture.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            requestedAt: fixture.now, requestSequence: 12
        )

        let wrongAttempt = try await fixture.store.beginBackgroundPodcastPreparation(
            subjectID: fixture.episodeID.rawValue, requestSequence: ticket.requestSequence,
            expectedAttemptCount: 2, at: fixture.now
        )
        XCTAssertNil(wrongAttempt)
        let unchanged = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(unchanged?.state, .pending)
        XCTAssertEqual(unchanged?.attemptCount, 0)

        let wrongSequence = try await fixture.store.beginBackgroundPodcastPreparation(
            subjectID: fixture.episodeID.rawValue, requestSequence: 11,
            expectedAttemptCount: 1, at: fixture.now
        )
        XCTAssertNil(wrongSequence)

        let claimed = try await fixture.store.beginBackgroundPodcastPreparation(
            subjectID: fixture.episodeID.rawValue, requestSequence: ticket.requestSequence,
            expectedAttemptCount: 1, at: fixture.now
        )
        XCTAssertEqual(claimed?.state, .running)
        XCTAssertEqual(claimed?.attemptCount, 1)

        let duplicatePass = try await fixture.store.beginBackgroundPodcastPreparation(
            subjectID: fixture.episodeID.rawValue, requestSequence: ticket.requestSequence,
            expectedAttemptCount: 1, at: fixture.now
        )
        XCTAssertNil(duplicatePass)
        let final = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(final?.state, .running)
        XCTAssertEqual(final?.attemptCount, 1)
    }

    func testUncertainAutomaticForegroundRunIsTerminalButUnmarkedRetryRemainsPending() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let marked = try await fixture.store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            requestSequence: 20,
            failureKind: WorkTicketForegroundAttemptMarker.automaticOffPeak.rawValue,
            to: .running, at: fixture.now
        )
        XCTAssertEqual(marked.attemptCount, 1)

        _ = try await fixture.store.reconcileWorkTickets(
            now: Timestamp(fixture.now.date.addingTimeInterval(10)), sequenceFloor: 0, importedDeferrals: []
        )
        let interrupted = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(interrupted?.state, .failed)
        XCTAssertEqual(interrupted?.attemptCount, 1)
        XCTAssertEqual(interrupted?.failureKind, WorkTicketFailure.interrupted.rawValue)

        let legacy = try await fixture.store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            requestSequence: 21, to: .running, at: Timestamp(fixture.now.date.addingTimeInterval(20))
        )
        XCTAssertEqual(legacy.attemptCount, 1)
        _ = try await fixture.store.reconcileWorkTickets(
            now: Timestamp(fixture.now.date.addingTimeInterval(30)), sequenceFloor: 0, importedDeferrals: []
        )
        let retried = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(retried?.state, .pending, "unmarked legacy work keeps its existing retry policy")
        XCTAssertEqual(retried?.attemptCount, 1)
    }

    func testCommittedCurrentOutcomeClosesMarkedForegroundRunAsSucceeded() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let startedAt = fixture.now
        let running = try await fixture.store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            requestSequence: 30,
            failureKind: WorkTicketForegroundAttemptMarker.automaticOffPeak.rawValue,
            to: .running, at: startedAt
        )
        let storedDownload = try await fixture.store.download(for: fixture.episodeID)
        let download = try XCTUnwrap(storedDownload)
        let mediaURL = try XCTUnwrap(download.localURL)
        let contentHash = try XCTUnwrap(download.contentHash)
        let revisionID = try await fixture.store.resolvePodcastRevision(
            itemID: fixture.episodeID, contentHash: contentHash
        )
        let committedAt = Timestamp(startedAt.date.addingTimeInterval(2))
        let revision = try AudioRevision(
            itemID: fixture.episodeID, revisionID: revisionID, durationSeconds: 10,
            byteCount: download.bytesReceived, contentHash: contentHash, mediaType: "audio/mpeg",
            createdAt: committedAt, schemaVersion: 3
        )
        let transcript = try Transcript(
            itemID: fixture.episodeID, revisionID: revisionID, availability: .available,
            text: "Committed fixture", timing: .none, updatedAt: committedAt
        )
        let outcome = PodcastPreparationOutcome(
            episodeID: fixture.episodeID, revisionID: revisionID, policyDigest: "fixture-policy",
            pipelineFingerprint: "fixture-pipeline", semanticVersion: "fixture", producedAt: committedAt
        )
        try await fixture.store.saveReadyRevision(
            revision, mediaURL: mediaURL, transcript: transcript, outcome: outcome
        )

        _ = try await fixture.store.reconcileWorkTickets(
            now: Timestamp(committedAt.date.addingTimeInterval(1)), sequenceFloor: 0, importedDeferrals: []
        )
        let saved = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(saved?.state, .succeeded)
        XCTAssertEqual(saved?.attemptCount, running.attemptCount)
        XCTAssertNil(saved?.failureKind)
    }

    func testStoppedOrSupersededWorkerCannotReplaceTheDownloadedRevision() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = fixture.store, item = fixture.episodeID
        let download = try await store.download(for: item)
        let original = try XCTUnwrap(download)
        let audio = try XCTUnwrap(original.localURL)
        let originalHash = try XCTUnwrap(original.contentHash)
        let originalID = try await store.resolvePodcastRevision(itemID: item, contentHash: originalHash)
        let source = try AudioRevision(
            itemID: item, revisionID: originalID, durationSeconds: 10, byteCount: original.bytesReceived,
            contentHash: originalHash, mediaType: "audio/mpeg", createdAt: fixture.now, schemaVersion: 3
        )
        try await store.saveReadyRevision(source, mediaURL: audio)
        let ticket = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: item.rawValue, requestSequence: 55,
            to: .running, at: fixture.now
        )
        let attempt = try PreparationAttemptIdentity(
            requestSequence: ticket.requestSequence, attemptCount: ticket.attemptCount
        )
        let finalURL = fixture.directory.appendingPathComponent("trimmed.mp3")
        try Data("trimmed".utf8).write(to: finalURL)
        let hash = "sha256:" + String(repeating: "b", count: 64)
        let finalID = try await store.resolvePodcastRevision(itemID: item, contentHash: hash)
        let revision = try AudioRevision(
            itemID: item, revisionID: finalID, durationSeconds: 7, byteCount: 7, contentHash: hash,
            mediaType: "audio/mpeg", createdAt: fixture.now, schemaVersion: 3
        )
        let prepared = try PodcastDownload(
            episodeID: item, status: .completed, bytesReceived: 7, expectedByteCount: 7,
            localURL: finalURL, contentHash: hash, updatedAt: fixture.now
        )
        let transcript = try Transcript(
            itemID: item, revisionID: finalID, availability: .available,
            text: "prepared audio", timing: .none, updatedAt: fixture.now
        )
        let outcome = PodcastPreparationOutcome(
            episodeID: item, revisionID: finalID, policyDigest: "test", pipelineFingerprint: "test",
            semanticVersion: "test", producedAt: fixture.now
        )
        for stopped in [true, false] {
            if !stopped {
                _ = try await store.readmitWorkTicket(
                    kind: .podcastPreparation, subjectID: item.rawValue, requestSequence: 56,
                    to: .running, at: fixture.now
                )
            }
            let run = BackgroundPreparationGuard(episodeID: item, attempt: attempt) { stopped }
            do {
                try await BackgroundPreparationGuard.$current.withValue(run) {
                    try await store.replaceReadyRevision(
                        revision, mediaURL: finalURL, transcript: transcript, download: prepared,
                        superseding: originalID, outcome: outcome
                    )
                }
                XCTFail("A stopped or superseded attempt cannot replace the downloaded audio.")
            } catch is CancellationError {}
            let current = try await store.readyRevision(for: item)
            let saved = try await store.download(for: item)
            let savedOutcome = try await store.preparationOutcome(for: item, revisionID: finalID)
            XCTAssertEqual(current?.revision.revisionID, originalID)
            XCTAssertEqual(saved?.localURL, audio)
            XCTAssertNil(savedOutcome)
        }
    }

    private struct Fixture {
        let directory: URL
        let store: LocalLibraryStore
        let episodeID: ItemID
        let now: Timestamp
    }

    private func makeFixture() async throws -> Fixture {
        let directory = OwnedTestTemp.root
            .appendingPathComponent("wilted-background-ticket-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let now = Timestamp(Date(timeIntervalSince1970: 1_797_181_800))
        let feedURL = URL(string: "https://feeds.example.test/background-ticket.xml")!
        let enclosureURL = URL(string: "https://media.example.test/background-ticket.mp3")!
        let guid = "background-ticket-fixture"
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let episodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: guid, enclosureURL: enclosureURL
        )
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Fixture", createdAt: now
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: now))
        try await store.save(episode: PodcastEpisode(
            itemID: episodeID, feedID: feedID, feedURL: feedURL, rssGUID: guid,
            title: "Fixture episode", publishedTime: now, enclosureURL: enclosureURL,
            enclosureMediaType: "audio/mpeg", createdAt: now
        ))
        let audioURL = directory.appendingPathComponent("downloaded-fixture.mp3")
        let audio = Data("synthetic audio input".utf8)
        try audio.write(to: audioURL)
        try await store.save(download: PodcastDownload(
            episodeID: episodeID, status: .completed, bytesReceived: Int64(audio.count),
            expectedByteCount: Int64(audio.count), localURL: audioURL,
            contentHash: "sha256:" + String(repeating: "a", count: 64), updatedAt: now
        ))
        return Fixture(directory: directory, store: store, episodeID: episodeID, now: now)
    }
}
