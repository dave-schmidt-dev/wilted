import Foundation
import WiltedDomain
import WiltedProducer
import XCTest
@testable import WiltedMac

/// Mark completed on a morning report's Larder row. Reports are audiobook-shaped rows, which the
/// podcast completion path passes over, so before this the button did nothing at all.
@MainActor
final class WiltedMacReportCompletionTests: XCTestCase {
    func testMarkCompletedOnAReportRowRecordsItPlayedAndTakesItOffTheLarder() async throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("report-completion"),
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            preferences: WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let store = try XCTUnwrap(model.store)

        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let itemID = try LocalLibraryStore.reportItemID(script: "completion", day: "completion")
        let revision = try AudioRevision(
            itemID: itemID, revisionID: try RevisionID(rawValue: "report-completion-revision"),
            durationSeconds: 120, byteCount: 1_024,
            contentHash: "sha256:" + String(repeating: "a", count: 64),
            mediaType: AudioAssembler.mediaType, createdAt: Timestamp(createdAt), schemaVersion: 1)
        let saved = try await store.saveMorningReport(MorningReportSave(
            itemID: itemID, revision: revision,
            mediaURL: store.mediaDirectory.appendingPathComponent("completion.m4a"),
            title: "Morning report, completion", createdAt: createdAt))
        XCTAssertEqual(saved, .saved(retired: []))
        await model.reloadLibraryRowsForTesting()
        await model.refreshPodcastQueueState()
        XCTAssertEqual(model.podcastQueueIDs, [itemID.rawValue], "the report sits on the Larder")
        let row = try XCTUnwrap(model.episodes.first { $0.id == itemID.rawValue })
        XCTAssertTrue(row.isReport)

        model.skipEpisode(row)
        await WiltedMacHeadless.eventually("the completion is saved") {
            model.podcastOperationMessage == "Finished Morning report, completion."
        }

        let state = try await store.playbackState(for: itemID, revisionID: revision.revisionID)
        XCTAssertEqual(state?.completed, true, "the report is recorded as played")
        XCTAssertEqual(state?.positionSeconds, 120)
        let durable = try await store.podcastQueueState().episodeIDs
        XCTAssertFalse(durable.contains(itemID), "the report left the Larder")
        XCTAssertFalse(model.podcastQueueIDs.contains(itemID.rawValue))
    }
}
