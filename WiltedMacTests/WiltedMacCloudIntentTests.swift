import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacCloudIntentTests: XCTestCase {
    func testReceiptFoldingIsExactRevisionBoundAndTerminalCompletionDominatesRestore() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "receipt-revision", title: "Receipt revision"
        )
        let stale = try entry.replacingAudio(Data(repeating: 0x6b, count: entry.audio.count))
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        let row = try XCTUnwrap(rig.row(entry.entryID))
        let wrongRevisionReceipt = try makeWiltedMacCloudReceipt(
            entryID: entry.entryID, revisionID: stale.revisionID, kind: .removed,
            epoch: rig.scope.epoch, resultCode: "accepted", sequence: 1
        )
        let deniedReceipt = try makeWiltedMacCloudReceipt(
            entryID: entry.entryID, revisionID: entry.revisionID, kind: .removed,
            epoch: rig.scope.epoch, resultCode: "revision_unavailable", sequence: 2
        )
        rig.model.applyCloudVisibility(receipts: [wrongRevisionReceipt, deniedReceipt], pending: [])
        XCTAssertTrue(rig.model.cloudLarderEpisodeIDs.contains(entry.entryID.rawValue))
        XCTAssertTrue(rig.model.larderWaitingEpisodes.contains { $0.id == row.id },
                      "a stale or denied receipt must leave the current row visible")

        let terminalReceipt = try makeWiltedMacCloudReceipt(
            entryID: entry.entryID, revisionID: entry.revisionID, kind: .restore,
            epoch: rig.scope.epoch, resultCode: "already_completed", sequence: 3
        )
        rig.model.applyCloudVisibility(receipts: [terminalReceipt], pending: [])
        XCTAssertFalse(rig.model.cloudLarderEpisodeIDs.contains(entry.entryID.rawValue),
                       "terminal completion must continue hiding the exact revision, even on restore")
        XCTAssertFalse(rig.model.larderWaitingEpisodes.contains { $0.id == entry.entryID.rawValue })
    }

    func testOfflineCloudListenerIntentIsDurableBeforeItsRowHides() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "durable-remove", title: "Durable removal"
        )
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry], failIntents: true)
        let row = try XCTUnwrap(rig.row(entry.entryID))

        let saved = await rig.model.queueCloudListenerAction(row, kind: .removed)

        XCTAssertTrue(saved, "the model reports the durable local save even when delivery is offline")
        XCTAssertFalse(rig.model.cloudLarderEpisodeIDs.contains(entry.entryID.rawValue))
        XCTAssertFalse(rig.model.larderWaitingEpisodes.contains { $0.id == entry.entryID.rawValue })
        XCTAssertTrue(rig.model.cloudOperationMessage?.contains("send it when connected") == true)
        let submitCount = await rig.transport.intentRequestCount()
        XCTAssertEqual(submitCount, 1)

        let reopenedDelivery = CloudDelivery(
            session: rig.session, scope: rig.scope,
            storageDirectory: rig.root.appendingPathComponent("cloud-cache", isDirectory: true)
        )
        let pending = try await reopenedDelivery.pendingIntents()
        let intent = try XCTUnwrap(pending.first)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(intent.scope, rig.scope)
        XCTAssertEqual(intent.entryID, entry.entryID)
        XCTAssertEqual(intent.revisionID, entry.revisionID)
        XCTAssertEqual(intent.kind, .removed)
        XCTAssertEqual(intent.expectedEpoch, rig.scope.epoch)
    }
}
