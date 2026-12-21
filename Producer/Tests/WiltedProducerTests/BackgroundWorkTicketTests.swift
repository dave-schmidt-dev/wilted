import Foundation
import XCTest
import WiltedDomain
@testable import WiltedProducer

final class BackgroundWorkTicketTests: XCTestCase {
    func testClaimChecksExpectedAttemptBeforeIncrementingAndRejectsDuplicatePass() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let snapshot = Data("fixture policy".utf8)
        let policy = try JSONSerialization.data(withJSONObject: [
            "kind": "offPeak", "admittedAt": fixture.now.date.timeIntervalSince1970,
            "window": ["start": ["hour": 1, "minute": 30], "end": ["hour": 5, "minute": 30]]
        ])
        let ticket = try await fixture.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue,
            policySnapshot: snapshot, processingPolicy: policy,
            requestedAt: fixture.now, requestSequence: 12
        )

        func claim(sequence: Int, attempt: Int, offset: TimeInterval = 0,
                   hash: String = "sha256:" + String(repeating: "a", count: 64),
                   foreground: Bool = false) async throws -> WorkTicket? {
            try await fixture.store.beginOffPeakPodcastPreparation(
                subjectID: fixture.episodeID.rawValue, requestSequence: sequence,
                expectedAttemptCount: attempt, opening: fixture.now.date.addingTimeInterval(offset),
                contentHash: hash, policySnapshot: snapshot, processingPolicy: policy,
                admittedAt: fixture.now.date, foreground: foreground, at: fixture.now
            )
        }

        let late = try await claim(sequence: ticket.requestSequence, attempt: 1, offset: -1)
        let changed = try await claim(sequence: ticket.requestSequence, attempt: 1, hash: "another-download")
        XCTAssertNil(late)
        XCTAssertNil(changed)
        let wrongAttempt = try await claim(sequence: ticket.requestSequence, attempt: 2)
        XCTAssertNil(wrongAttempt)
        let unchanged = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(unchanged?.state, .pending)
        XCTAssertEqual(unchanged?.attemptCount, 0)

        let wrongSequence = try await claim(sequence: 11, attempt: 1)
        XCTAssertNil(wrongSequence)

        let claimed = try await claim(sequence: ticket.requestSequence, attempt: 1, foreground: true)
        XCTAssertEqual(claimed?.state, .running)
        XCTAssertEqual(claimed?.attemptCount, 1)
        XCTAssertEqual(claimed?.failureKind, WorkTicketForegroundAttemptMarker.automaticOffPeak.rawValue)
        XCTAssertEqual(claimed?.policySnapshot, snapshot)

        let duplicatePass = try await claim(sequence: ticket.requestSequence, attempt: 1)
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

    func testReconcileReportsSkippedDeferralWhenSequenceDiffersAndLeavesTicketUnchanged() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let subjectID = fixture.episodeID.rawValue
        let before = try await fixture.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: subjectID,
            requestedAt: fixture.now, requestSequence: 12
        )

        let reconciliation = try await fixture.store.reconcileWorkTickets(
            now: Timestamp(fixture.now.date.addingTimeInterval(60)),
            sequenceFloor: 12,
            importedDeferrals: [
                WorkTicketImportedDeferral(
                    subjectID: subjectID,
                    policySnapshot: Data("snapshot".utf8),
                    processingPolicy: Data("policy".utf8),
                    requestSequence: 11
                )
            ]
        )

        XCTAssertEqual(reconciliation.importedDeferralCount, 0)
        XCTAssertEqual(reconciliation.skippedDeferralSubjectIDs, [subjectID])
        XCTAssertTrue(reconciliation.errors.isEmpty)
        let after = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: subjectID)
        XCTAssertEqual(after, before)
    }

    func testReconcileDoesNotReportDeferralWhoseTicketAlreadyOwnsItsPolicy() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let subjectID = fixture.episodeID.rawValue
        _ = try await fixture.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: subjectID,
            policySnapshot: Data("owned".utf8), processingPolicy: Data("owned policy".utf8),
            requestedAt: fixture.now, requestSequence: 12
        )

        let reconciliation = try await fixture.store.reconcileWorkTickets(
            now: Timestamp(fixture.now.date.addingTimeInterval(60)),
            sequenceFloor: 12,
            importedDeferrals: [
                WorkTicketImportedDeferral(
                    subjectID: subjectID,
                    policySnapshot: Data("snapshot".utf8),
                    processingPolicy: Data("policy".utf8),
                    requestSequence: 12
                )
            ]
        )

        XCTAssertEqual(reconciliation.importedDeferralCount, 0)
        XCTAssertTrue(reconciliation.skippedDeferralSubjectIDs.isEmpty)
    }

    func testReconcileUpdatesTicketUpdatedAtOnMatchingDeferralHandOff() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let subjectID = fixture.episodeID.rawValue
        _ = try await fixture.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: subjectID,
            requestedAt: fixture.now, requestSequence: 15
        )
        let handOffAt = Timestamp(fixture.now.date.addingTimeInterval(120))
        let snapshot = Data("matched snapshot".utf8)
        let processing = Data("matched policy".utf8)

        let reconciliation = try await fixture.store.reconcileWorkTickets(
            now: handOffAt,
            sequenceFloor: 15,
            importedDeferrals: [
                WorkTicketImportedDeferral(
                    subjectID: subjectID,
                    policySnapshot: snapshot,
                    processingPolicy: processing,
                    requestSequence: 15
                )
            ]
        )

        XCTAssertEqual(reconciliation.importedDeferralCount, 1)
        XCTAssertTrue(reconciliation.skippedDeferralSubjectIDs.isEmpty)
        XCTAssertTrue(reconciliation.errors.isEmpty)
        let after = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: subjectID)
        XCTAssertEqual(after?.requestSequence, 15)
        XCTAssertEqual(after?.policySnapshot, snapshot)
        XCTAssertEqual(after?.processingPolicy, processing)
        XCTAssertEqual(after?.requestedAt, fixture.now)
        XCTAssertEqual(after?.updatedAt, handOffAt)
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
