import CryptoKit
import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Morning report media reclaim")
struct LocalLibraryStoreReportReclaimTests {
    private struct Fixture {
        let root: URL
        let store: LocalLibraryStore
    }

    private func fixture(_ name: String) throws -> Fixture {
        let root = try AudiobookTestAudio.ownedDirectory("report-reclaim-\(name)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("media", isDirectory: true),
            withIntermediateDirectories: true
        )
        return Fixture(root: root, store: try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite")))
    }

    private func makeSave(
        _ fixture: Fixture,
        script: String,
        day: String,
        createdAt: Date,
        mediaURL: URL? = nil,
        revisionIDOverride: RevisionID? = nil,
        contentHashOverride: String? = nil
    ) throws -> MorningReportSave {
        let itemID = try LocalLibraryStore.reportItemID(script: script, day: day)
        let url = mediaURL ?? fixture.store.mediaDirectory
            .appendingPathComponent("report-\(day)-\(UUID().uuidString).m4a")
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("audio-\(script)-\(day)".utf8).write(to: url)
        }
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let revisionID = try revisionIDOverride ?? RevisionID.derive(
            extractedTextSHA256: SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined(),
            voiceID: "daemon-default",
            synthesisSettingsCanonicalJSON: "{}",
            audioFormatCanonicalJSON: "{\"container\":\"m4a\"}"
        )
        let revision = try AudioRevision(
            itemID: itemID,
            revisionID: revisionID,
            durationSeconds: 30,
            byteCount: Int64(data.count),
            contentHash: contentHashOverride ?? "sha256:\(digest)",
            mediaType: AudioAssembler.mediaType,
            createdAt: Timestamp(createdAt),
            schemaVersion: 1
        )
        return MorningReportSave(
            itemID: itemID,
            revision: revision,
            mediaURL: url,
            title: "Morning report, \(day)",
            createdAt: createdAt
        )
    }

    @Test func testRetiredReportDeletesExclusiveAudioAndRevisionAfterSave() async throws {
        let fixture = try fixture("exclusive")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store

        let first = try makeSave(fixture, script: "day-one", day: "December 1", createdAt: Date(timeIntervalSince1970: 1_000))
        _ = try await store.saveMorningReport(first)
        let second = try makeSave(fixture, script: "day-two", day: "December 2", createdAt: Date(timeIntervalSince1970: 2_000))

        let candidates = try await store.morningReportRetireCandidates(excluding: second.itemID)
        #expect(candidates == [first.itemID])

        let saved = try await store.saveMorningReport(second, retiringLeased: candidates)
        #expect(saved.outcome == .saved(retired: [first.itemID]))
        #expect(saved.retiredMediaURLs == [first.mediaURL])
        // Records were removed in the same save; the file still exists until the caller reclaims it.
        #expect(try await store.readyRevision(for: first.itemID) == nil)
        #expect(try await store.revisions(for: first.itemID).isEmpty)
        #expect(FileManager.default.fileExists(atPath: first.mediaURL.path))

        let report = await store.deleteMediaIfUnreferenced(saved.retiredMediaURLs)
        #expect(report.files == 1)
        #expect(!FileManager.default.fileExists(atPath: first.mediaURL.path))
        #expect(FileManager.default.fileExists(atPath: second.mediaURL.path))
        #expect(try await store.readyRevision(for: second.itemID)?.mediaURL == second.mediaURL)
        #expect(try await store.podcastQueueState().episodeIDs == [second.itemID])
    }

    @Test func testRetiredReportKeepsSharedAndSymlinkAliasedMedia() async throws {
        let fixture = try fixture("shared-symlink")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let media = store.mediaDirectory

        // 1) Direct shared path referenced by another surviving revision.
        let sharedURL = media.appendingPathComponent("shared-report.m4a")
        try Data("shared-audio".utf8).write(to: sharedURL)
        let first = try makeSave(
            fixture, script: "shared-one", day: "December 1",
            createdAt: Date(timeIntervalSince1970: 1_000), mediaURL: sharedURL
        )
        _ = try await store.saveMorningReport(first)

        let survivorItemID = try ItemID.audiobook(contentDigest: String(repeating: "1", count: 64), layout: "book", volume: 0)
        let survivorRevision = try AudioRevision(
            itemID: survivorItemID,
            revisionID: try RevisionID(rawValue: "rev-shared-survivor"),
            durationSeconds: 30,
            byteCount: 12,
            contentHash: first.revision.contentHash,
            mediaType: AudioAssembler.mediaType,
            createdAt: Timestamp(Date(timeIntervalSince1970: 1_100)),
            schemaVersion: 1
        )
        try await store.saveReadyRevision(survivorRevision, mediaURL: sharedURL)

        let second = try makeSave(fixture, script: "shared-two", day: "December 2", createdAt: Date(timeIntervalSince1970: 2_000))
        let firstCandidates = try await store.morningReportRetireCandidates(excluding: second.itemID)
        let firstResult = try await store.saveMorningReport(second, retiringLeased: firstCandidates)
        #expect(firstResult.outcome == .saved(retired: [first.itemID]))
        let sharedDelete = await store.deleteMediaIfUnreferenced(firstResult.retiredMediaURLs)
        #expect(sharedDelete.files == 0)
        #expect(FileManager.default.fileExists(atPath: sharedURL.path))

        // 2) Symlink alias in the library referenced by another surviving revision.
        let aliasURL = media.appendingPathComponent("second-alias.m4a")
        try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: second.mediaURL)
        let aliasItemID = try ItemID.audiobook(contentDigest: String(repeating: "2", count: 64), layout: "book", volume: 0)
        let aliasRevision = try AudioRevision(
            itemID: aliasItemID,
            revisionID: try RevisionID(rawValue: "rev-alias-survivor"),
            durationSeconds: 30,
            byteCount: second.revision.byteCount,
            contentHash: second.revision.contentHash,
            mediaType: AudioAssembler.mediaType,
            createdAt: Timestamp(Date(timeIntervalSince1970: 2_100)),
            schemaVersion: 1
        )
        try await store.saveReadyRevision(aliasRevision, mediaURL: aliasURL)

        let third = try makeSave(fixture, script: "shared-three", day: "December 3", createdAt: Date(timeIntervalSince1970: 3_000))
        let secondCandidates = try await store.morningReportRetireCandidates(excluding: third.itemID)
        let secondResult = try await store.saveMorningReport(third, retiringLeased: secondCandidates)
        #expect(secondResult.outcome == .saved(retired: [second.itemID]))
        let aliasDelete = await store.deleteMediaIfUnreferenced(secondResult.retiredMediaURLs)
        #expect(aliasDelete.files == 0)
        #expect(FileManager.default.fileExists(atPath: second.mediaURL.path))

        // 3) In-flight registration via a symlinked directory also protects the resolved target.
        let realDir = media.appendingPathComponent("real-dir", isDirectory: true)
        let linkDir = media.appendingPathComponent("link-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        let inFlightTarget = realDir.appendingPathComponent("in-flight-target.m4a")
        try Data("in-flight".utf8).write(to: inFlightTarget)
        let inFlightAlias = linkDir.appendingPathComponent("in-flight-target.m4a")
        store.inFlightMedia.begin(inFlightAlias)
        defer { store.inFlightMedia.end(inFlightAlias) }

        #expect(store.inFlightMedia.isInFlight(inFlightTarget))
        let inFlightDelete = await store.deleteMediaIfUnreferenced([inFlightTarget])
        #expect(inFlightDelete.files == 0)
        #expect(FileManager.default.fileExists(atPath: inFlightTarget.path))
    }

    @Test func testRetiredReportKeepsFileInsideSymlinkedDirectoryResolvingOutsideLibrary() async throws {
        let fixture = try fixture("symlink-outside")
        let outsideDir = try AudiobookTestAudio.ownedDirectory("report-outside")
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: outsideDir)
        }
        let store = fixture.store
        let escapeDir = store.mediaDirectory.appendingPathComponent("escape", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: escapeDir, withDestinationURL: outsideDir)

        let outsideFile = outsideDir.appendingPathComponent("external.m4a")
        try Data("do-not-delete".utf8).write(to: outsideFile)
        let escapedURL = escapeDir.appendingPathComponent("external.m4a")

        let first = try makeSave(
            fixture, script: "escaped-one", day: "December 1",
            createdAt: Date(timeIntervalSince1970: 1_000), mediaURL: escapedURL
        )
        _ = try await store.saveMorningReport(first)

        let second = try makeSave(fixture, script: "escaped-two", day: "December 2", createdAt: Date(timeIntervalSince1970: 2_000))
        let candidates = try await store.morningReportRetireCandidates(excluding: second.itemID)
        let result = try await store.saveMorningReport(second, retiringLeased: candidates)
        #expect(result.outcome == .saved(retired: [first.itemID]))

        let deleteReport = await store.deleteMediaIfUnreferenced(result.retiredMediaURLs)
        #expect(deleteReport.files == 0)
        #expect(FileManager.default.fileExists(atPath: outsideFile.path))
    }

    @Test func testPartlyPlayedAndQueueCurrentReportsAreNotRetiredAndKeepRowsAndAudio() async throws {
        let fixture = try fixture("started-and-current")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store

        let partlyPlayed = try makeSave(
            fixture, script: "partly-played", day: "December 1", createdAt: Date(timeIntervalSince1970: 1_000)
        )
        _ = try await store.saveMorningReport(partlyPlayed)
        try await store.save(playback: PlaybackState(
            itemID: partlyPlayed.itemID,
            revisionID: partlyPlayed.revision.revisionID,
            sessionID: "session",
            sequence: 1,
            positionSeconds: 12,
            durationSeconds: partlyPlayed.revision.durationSeconds,
            completed: false,
            intent: .progress,
            deviceID: "mac",
            updatedAt: Timestamp(Date(timeIntervalSince1970: 1_200))
        ))

        let queueCurrent = try makeSave(
            fixture, script: "queue-current", day: "December 2", createdAt: Date(timeIntervalSince1970: 2_000)
        )
        _ = try await store.saveMorningReport(queueCurrent)
        let beforeQueue = try await store.podcastQueueState()
        #expect(beforeQueue.episodeIDs == [queueCurrent.itemID, partlyPlayed.itemID])
        try await store.replacePodcastQueue(
            try PodcastQueueState(episodeIDs: beforeQueue.episodeIDs, currentEpisodeID: queueCurrent.itemID)
        )

        let newest = try makeSave(
            fixture, script: "newest", day: "December 3", createdAt: Date(timeIntervalSince1970: 3_000)
        )
        #expect(try await store.morningReportRetireCandidates(excluding: newest.itemID).isEmpty)

        // Even if the caller passes both IDs as leased (e.g. playback started after candidate read),
        // the transaction re-checks eligibility and protects both reports.
        let result = try await store.saveMorningReport(
            newest, retiringLeased: [partlyPlayed.itemID, queueCurrent.itemID]
        )
        #expect(result.outcome == .saved(retired: []))
        #expect(result.retiredMediaURLs.isEmpty)

        let books = try await store.audiobooks()
        #expect(books.first { $0.itemID == partlyPlayed.itemID }?.isRemoved == false)
        #expect(books.first { $0.itemID == queueCurrent.itemID }?.isRemoved == false)
        #expect(books.first { $0.itemID == newest.itemID }?.isRemoved == false)

        let queueAfter = try await store.podcastQueueState()
        #expect(queueAfter.episodeIDs == [newest.itemID, queueCurrent.itemID, partlyPlayed.itemID])
        #expect(queueAfter.currentEpisodeID == queueCurrent.itemID)

        #expect(try await store.readyRevision(for: partlyPlayed.itemID)?.mediaURL == partlyPlayed.mediaURL)
        #expect(try await store.readyRevision(for: queueCurrent.itemID)?.mediaURL == queueCurrent.mediaURL)
        #expect(FileManager.default.fileExists(atPath: partlyPlayed.mediaURL.path))
        #expect(FileManager.default.fileExists(atPath: queueCurrent.mediaURL.path))
    }

    @Test func testFailedMorningReportSaveKeepsPreviousReportRecordAndMedia() async throws {
        let fixture = try fixture("failed-save")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store

        let first = try makeSave(fixture, script: "first", day: "December 1", createdAt: Date(timeIntervalSince1970: 1_000))
        _ = try await store.saveMorningReport(first)

        // 1) Failure before commit via immutableRevision collision.
        let conflicting = try makeSave(
            fixture,
            script: "conflicting",
            day: "December 2",
            createdAt: Date(timeIntervalSince1970: 2_000),
            revisionIDOverride: first.revision.revisionID,
            contentHashOverride: "sha256:" + String(repeating: "f", count: 64)
        )
        let candidates = try await store.morningReportRetireCandidates(excluding: conflicting.itemID)
        #expect(candidates == [first.itemID])
        await #expect(throws: LocalLibraryStoreError.immutableRevision(first.revision.revisionID, site: .readyRevision)) {
            try await store.saveMorningReport(conflicting, retiringLeased: candidates)
        }
        #expect(try await store.audiobooks().first { $0.itemID == first.itemID }?.isRemoved == false)
        #expect(try await store.readyRevision(for: first.itemID)?.mediaURL == first.mediaURL)
        #expect(try await store.podcastQueueState().episodeIDs == [first.itemID])
        #expect(FileManager.default.fileExists(atPath: first.mediaURL.path))

        // 2) Failure after staging retirement and deletion via task cancellation right before save.
        let cancelled = try makeSave(fixture, script: "cancelled", day: "December 3", createdAt: Date(timeIntervalSince1970: 3_000))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.saveMorningReport(cancelled, retiringLeased: candidates)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(try await store.audiobooks().first { $0.itemID == first.itemID }?.isRemoved == false)
        #expect(try await store.hasMorningReport(cancelled.itemID) == false)
        #expect(try await store.readyRevision(for: first.itemID)?.mediaURL == first.mediaURL)
        #expect(try await store.podcastQueueState().episodeIDs == [first.itemID])
        #expect(FileManager.default.fileExists(atPath: first.mediaURL.path))
    }

    @Test func testUnleasedEarlierReportStaysUnretiredWithQueueRowAndMediaIntact() async throws {
        let fixture = try fixture("unleased")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store

        let first = try makeSave(fixture, script: "unleased-one", day: "December 1", createdAt: Date(timeIntervalSince1970: 1_000))
        _ = try await store.saveMorningReport(first)
        let second = try makeSave(fixture, script: "unleased-two", day: "December 2", createdAt: Date(timeIntervalSince1970: 2_000))

        // Empty leased set simulates a refused media deletion lease.
        let result = try await store.saveMorningReport(second, retiringLeased: [])
        #expect(result.outcome == .saved(retired: []))
        #expect(result.retiredMediaURLs.isEmpty)
        #expect(try await store.audiobooks().first { $0.itemID == first.itemID }?.isRemoved == false)
        #expect(try await store.readyRevision(for: first.itemID)?.mediaURL == first.mediaURL)
        #expect(try await store.podcastQueueState().episodeIDs == [second.itemID, first.itemID])
        #expect(FileManager.default.fileExists(atPath: first.mediaURL.path))
    }
}
