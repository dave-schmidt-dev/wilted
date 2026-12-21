import AVFoundation
import CryptoKit
import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Morning report store")
struct LocalLibraryStoreReportTests {
    private struct Fixture {
        let root: URL
        let store: LocalLibraryStore
    }

    private func fixture() throws -> Fixture {
        let root = try AudiobookTestAudio.ownedDirectory("report")
        return Fixture(root: root, store: try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite")))
    }

    private func tone(seconds: Double) -> [Float] {
        let rate = 24_000.0
        return (0..<Int(seconds * rate)).map { Float(0.3 * sin(2 * .pi * 440 * Double($0) / rate)) }
    }

    /// Writes a real report file and builds its save for `script` on `day`.
    private func makeSave(
        _ fixture: Fixture, script: String, day: String, createdAt: Date, transcriptText: String? = nil
    ) throws -> MorningReportSave {
        let itemID = try LocalLibraryStore.reportItemID(script: script, day: day)
        let media = fixture.store.mediaDirectory
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let url = media.appendingPathComponent("report-\(itemID.rawValue)-\(UUID().uuidString).m4a")
        let duration = try MorningReportAudio.write(samples: tone(seconds: 2), sampleRate: 24_000, to: url)
        let hash = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        let revision = try AudioRevision(
            itemID: itemID,
            revisionID: RevisionID.derive(
                extractedTextSHA256: SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined(), voiceID: "daemon-default", synthesisSettingsCanonicalJSON: "{}",
                audioFormatCanonicalJSON: "{\"container\":\"m4a\"}"),
            durationSeconds: duration, byteCount: Int64(try Data(contentsOf: url).count), contentHash: "sha256:\(hash)",
            mediaType: AudioAssembler.mediaType, createdAt: Timestamp(createdAt), schemaVersion: 1)
        return MorningReportSave(
            itemID: itemID, revision: revision, mediaURL: url, title: "Morning report, \(day)",
            createdAt: createdAt, transcriptText: transcriptText)
    }

    @Test func aNewReportRetiresThePreviousUnplayedOneAndSitsFirstInTheQueue() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let other = try ItemID.audiobook(contentDigest: String(repeating: "a", count: 64), layout: "x", volume: 0)
        try await store.addPodcastQueueEpisode(other)

        let first = try makeSave(fixture, script: "one", day: "October 9", createdAt: Date(timeIntervalSince1970: 1_000))
        #expect(try await store.saveMorningReport(first) == .saved(retired: []))
        #expect(try await store.podcastQueueState().episodeIDs == [first.itemID, other])

        let second = try makeSave(fixture, script: "two", day: "October 10", createdAt: Date(timeIntervalSince1970: 2_000))
        #expect(try await store.saveMorningReport(second) == .saved(retired: [first.itemID]))

        #expect(try await store.podcastQueueState().episodeIDs == [second.itemID, other])
        let books = try await store.audiobooks()
        #expect(books.first { $0.itemID == first.itemID }?.isRemoved == true)
        #expect(books.first { $0.itemID == second.itemID }?.isRemoved == false)
        #expect(books.allSatisfy { $0.sourceFormat == LocalLibraryStore.reportSourceFormat })
        #expect(try await store.readyRevision(for: first.itemID) == nil)
        #expect(!FileManager.default.fileExists(atPath: first.mediaURL.path))
        #expect(FileManager.default.fileExists(atPath: second.mediaURL.path))
        // Saving the same report again changes nothing.
        let duplicateWithTranscript = try makeSave(
            fixture, script: "two", day: "October 10", createdAt: Date(timeIntervalSince1970: 2_000),
            transcriptText: "must not be written")
        #expect(try await store.saveMorningReport(duplicateWithTranscript) == .alreadyExists)
        #expect(try await store.latestTranscript(for: second.itemID) == nil)
        #expect(try await store.podcastQueueState().episodeIDs == [second.itemID, other])
    }

    @Test func aReportFinishedThroughItsPlaybackRecordIsNotRetired() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let first = try makeSave(fixture, script: "one", day: "October 9", createdAt: Date(timeIntervalSince1970: 1_000))
        #expect(try await store.saveMorningReport(first) == .saved(retired: []))
        // Reports finish through a completed playback record only; they never get a listening record.
        let duration = first.revision.durationSeconds
        try await store.save(playback: PlaybackState(
            itemID: first.itemID, revisionID: first.revision.revisionID, sessionID: "session",
            sequence: 1, positionSeconds: duration, durationSeconds: duration, completed: true,
            intent: .progress, deviceID: "mac", updatedAt: Timestamp(Date(timeIntervalSince1970: 1_500))))

        let second = try makeSave(fixture, script: "two", day: "October 10", createdAt: Date(timeIntervalSince1970: 2_000))
        #expect(try await store.saveMorningReport(second) == .saved(retired: []))
        let books = try await store.audiobooks()
        #expect(books.first { $0.itemID == first.itemID }?.isRemoved == false)
        // Played or not, yesterday's report leaves the queue; the new one sits first.
        #expect(try await store.podcastQueueState().episodeIDs == [second.itemID])
    }

    @Test func dequeueFinishedMorningReportTakesOnlyACompletedReport() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let report = try makeSave(fixture, script: "one", day: "October 9", createdAt: Date(timeIntervalSince1970: 1_000))
        _ = try await store.saveMorningReport(report)
        let other = try ItemID.audiobook(contentDigest: String(repeating: "b", count: 64), layout: "x", volume: 0)
        try await store.addPodcastQueueEpisode(other)
        // Not yet played: stays.
        #expect(try await store.dequeueFinishedMorningReport(report.itemID) == false)
        // Not a report: stays.
        #expect(try await store.dequeueFinishedMorningReport(other) == false)
        let duration = report.revision.durationSeconds
        try await store.save(playback: PlaybackState(
            itemID: report.itemID, revisionID: report.revision.revisionID, sessionID: "session",
            sequence: 1, positionSeconds: duration, durationSeconds: duration, completed: true,
            intent: .progress, deviceID: "mac", updatedAt: Timestamp(Date(timeIntervalSince1970: 1_500))))
        #expect(try await store.dequeueFinishedMorningReport(report.itemID) == true)
        #expect(try await store.podcastQueueState().episodeIDs == [other])
        #expect(try await store.audiobooks().first { $0.itemID == report.itemID }?.isRemoved == false)
    }

    @Test func launchCleanupTakesOnlyCompletedReportsOutOfTheQueue() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let report = try makeSave(fixture, script: "one", day: "December 18", createdAt: Date(timeIntervalSince1970: 1_000))
        _ = try await store.saveMorningReport(report)
        let other = try ItemID.audiobook(contentDigest: String(repeating: "c", count: 64), layout: "x", volume: 0)
        try await store.addPodcastQueueEpisode(other)
        // Unplayed: nothing to clear.
        #expect(try await store.dequeueFinishedMorningReports() == 0)
        let duration = report.revision.durationSeconds
        try await store.save(playback: PlaybackState(
            itemID: report.itemID, revisionID: report.revision.revisionID, sessionID: "session",
            sequence: 1, positionSeconds: duration, durationSeconds: duration, completed: true,
            intent: .progress, deviceID: "mac", updatedAt: Timestamp(Date(timeIntervalSince1970: 1_500))))
        #expect(try await store.dequeueFinishedMorningReports() == 1)
        #expect(try await store.podcastQueueState().episodeIDs == [other])
        #expect(try await store.audiobooks().first { $0.itemID == report.itemID }?.isRemoved == false)
        #expect(try await store.dequeueFinishedMorningReports() == 0)
    }

    @Test func aSavedReportStoresItsTranscriptForTheSameRevision() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let save = try makeSave(
            fixture, script: "spoken report", day: "October 11",
            createdAt: Date(timeIntervalSince1970: 3_000), transcriptText: "spoken report")

        #expect(try await fixture.store.saveMorningReport(save) == .saved(retired: []))
        let transcript = try await fixture.store.latestTranscript(for: save.itemID)
        #expect(transcript?.availability == .available)
        #expect(transcript?.text == "spoken report")
        #expect(transcript?.revisionID == save.revision.revisionID)
    }

    @Test func anOversizedReportTranscriptStoresAvailabilityWithoutText() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let save = try makeSave(
            fixture, script: "large report", day: "October 12",
            createdAt: Date(timeIntervalSince1970: 4_000),
            transcriptText: String(repeating: "x", count: Transcript.maximumTextUTF8Bytes + 1))

        #expect(try await fixture.store.saveMorningReport(save) == .saved(retired: []))
        let transcript = try await fixture.store.latestTranscript(for: save.itemID)
        #expect(transcript?.availability == .oversized)
        #expect(transcript?.text == nil)
        #expect(transcript?.revisionID == save.revision.revisionID)
    }

    @Test func aSavedReportFileLoadsWithAVURLAsset() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let save = try makeSave(fixture, script: "three", day: "October 10", createdAt: Date())
        _ = try await fixture.store.saveMorningReport(save)
        #expect(save.mediaURL.pathExtension == "m4a")
        let loaded = try await AVURLAsset(url: save.mediaURL).load(.duration).seconds
        #expect(abs(loaded - 2) < 0.2)
        let ready = try await fixture.store.podcastLibrarySnapshot().readyRevisions[save.itemID]
        #expect(ready?.mediaURL == save.mediaURL)
    }

    @Test func hasMorningReportIsFalseUntilTheReportIsSaved() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let save = try makeSave(fixture, script: "four", day: "October 10", createdAt: Date())
        #expect(try await fixture.store.hasMorningReport(save.itemID) == false)
        _ = try await fixture.store.saveMorningReport(save)
        #expect(try await fixture.store.hasMorningReport(save.itemID))
    }
}
