import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltediOS

@MainActor
final class LibraryCloudCatalogTests: XCTestCase {
    func testReceiptLogUsesItsOwnSequenceAndRemovalCanBeRestored() throws {
        let item = try makeItem(sequence: 9_000, hash: String(repeating: "a", count: 64))
        let removed = try receipt(item: item, kind: .removed, result: "accepted", sequence: 1)
        let restored = try receipt(item: item, kind: .restore, result: "accepted", sequence: 2)

        XCTAssertTrue(try cloudState(item: item, receipts: [removed]).hiddenByCloudOutcome(item.entryID),
                      "a low receipt sequence must still affect a high catalog insertion sequence")
        XCTAssertFalse(try cloudState(item: item, receipts: [removed]).readyItemIDs.contains(item.entryID))
        XCTAssertFalse(try cloudState(item: item, receipts: [removed, restored]).hiddenByCloudOutcome(item.entryID),
                       "an acknowledged restore reverses an earlier removal")
        XCTAssertTrue(try cloudState(item: item, receipts: [removed, restored]).readyItemIDs.contains(item.entryID))
    }

    func testCompletionDominatesLaterRestore() throws {
        let item = try makeItem(sequence: 40, hash: String(repeating: "b", count: 64))
        let removed = try receipt(item: item, kind: .removed, result: "accepted", sequence: 10)
        let completed = try receipt(item: item, kind: .completed, result: "accepted", sequence: 11)
        let restored = try receipt(item: item, kind: .restore, result: "already_visible", sequence: 12)

        XCTAssertTrue(try cloudState(item: item, receipts: [removed, completed, restored])
            .hiddenByCloudOutcome(item.entryID))
    }

    func testPendingDecisionAndReceiptApplyOnlyToTheirExactRevision() throws {
        let old = try makeItem(sequence: 3, hash: String(repeating: "c", count: 64))
        let replacement = try makeItem(sequence: 8_000, hash: String(repeating: "d", count: 64))
        let staleReceipt = try receipt(item: old, kind: .completed, result: "accepted", sequence: 1)
        let scope = try makeScope()
        let staleIntent = try CloudListenerIntent(scope: scope, entryID: old.entryID,
            revisionID: old.revisionID!, kind: .removed)

        XCTAssertFalse(try cloudState(item: replacement, receipts: [staleReceipt])
            .hiddenByCloudOutcome(replacement.entryID))
        XCTAssertFalse(try cloudState(item: replacement, pending: [staleIntent])
            .hiddenByCloudOutcome(replacement.entryID))
    }

    func testQueuedRemovalHidesAndAlreadyCompletedRestoreRemainsTerminal() throws {
        let item = try makeItem(sequence: 15_000, hash: String(repeating: "9", count: 64))
        let queuedRemoval = try receipt(item: item, kind: .removed, result: "queued", sequence: 1)
        let completedRestore = try receipt(item: item, kind: .restore, result: "already_completed", sequence: 2)

        XCTAssertTrue(try cloudState(item: item, receipts: [queuedRemoval]).hiddenByCloudOutcome(item.entryID))
        XCTAssertTrue(try cloudState(item: item, receipts: [queuedRemoval, completedRestore])
            .hiddenByCloudOutcome(item.entryID))
    }

    func testPendingActionsFoldInOutboxOrder() throws {
        let item = try makeItem(sequence: 250, hash: String(repeating: "8", count: 64))
        let scope = try makeScope()
        let remove = try CloudListenerIntent(scope: scope, entryID: item.entryID,
            revisionID: try XCTUnwrap(item.revisionID), kind: .removed)
        let restore = try CloudListenerIntent(scope: scope, entryID: item.entryID,
            revisionID: try XCTUnwrap(item.revisionID), kind: .restore)

        XCTAssertFalse(try cloudState(item: item, pending: [remove, restore]).hiddenByCloudOutcome(item.entryID))
        XCTAssertTrue(try cloudState(item: item, pending: [restore, remove]).hiddenByCloudOutcome(item.entryID))
    }

    func testPinnedResetOmissionWithdrawsButDeltaOmissionDoesNot() throws {
        let previous = try makeItem(sequence: 900, hash: String(repeating: "7", count: 64))
        XCTAssertTrue(LibraryCloudState.requiresPreparationWithdrawal(
            previous: previous, current: nil, resetRequired: true))
        XCTAssertFalse(LibraryCloudState.requiresPreparationWithdrawal(
            previous: previous, current: nil, resetRequired: false),
            "only a complete reset makes omission authoritative")
    }

    func testCloudPlaybackUsesPreparedDurationWhenSourceDurationDiffers() throws {
        let item = try makeItem(sequence: 901, hash: String(repeating: "6", count: 64))
        XCTAssertEqual(LibraryAppModel.cloudPlaybackDuration(item), 1.0)
    }

    private func cloudState(item: CloudCatalogItem, receipts: [CloudIntentReceipt] = [],
                            pending: [CloudListenerIntent] = []) throws -> LibraryCloudState {
        let scope = try makeScope()
        let state = LibraryCloudState(delivery: nil, ownerBinding: nil, mediaCache: nil,
            storeURL: URL(fileURLWithPath: "/dev/null"))
        state.catalog = CloudCatalogSnapshot(scope: scope, entries: [item],
            cursor: CloudCatalogCursor(afterSequence: 0), resetRequired: false)
        state.receipts = Dictionary(receipts.map { ($0.operationID, $0) },
            uniquingKeysWith: { _, newest in newest })
        state.replacePendingIntents(pending)
        return state
    }

    private func receipt(item: CloudCatalogItem, kind: CloudListenerIntent.Kind,
                         result: String, sequence: Int64) throws -> CloudIntentReceipt {
        let object: [String: Any] = [
            "operationID": UUID().uuidString.lowercased(),
            "episodeID": item.entryID.rawValue,
            "revisionID": try XCTUnwrap(item.revisionID).rawValue,
            "kind": kind.rawValue,
            "expectedEpoch": 0,
            "acceptedEpoch": 0,
            "resultCode": result,
            "serverSequence": sequence,
        ]
        return try JSONDecoder().decode(CloudIntentReceipt.self,
            from: JSONSerialization.data(withJSONObject: object))
    }

    private func makeItem(sequence: Int64, hash: String) throws -> CloudCatalogItem {
        let entryID = try ItemID(rawValue: "episode-fixture")
        let contentHash = "sha256:\(hash)"
        let revisionID = try RevisionID.derive(podcastDownloadedAudioItemID: entryID, contentHash: contentHash)
        let provenance: [String: Any] = [
            "runtime": [
                "engineVersion": "fixture", "architecture": "x86_64", "pythonVersion": "3.13",
                "sherpaOnnxVersion": "fixture", "numpyVersion": "fixture", "ffmpegVersion": "fixture",
                "modelID": "fixture", "modelRevision": "fixture", "modelSHA256": [:], "promptVersion": "fixture",
            ],
            "runtimeFingerprint": "sha256:\(String(repeating: "e", count: 64))",
            "policyVersion": "fixture", "labelProvider": "fixture", "labelModel": "fixture",
        ]
        let revision: [String: Any] = [
            "revisionID": revisionID.rawValue,
            "manifestSHA256": String(repeating: "f", count: 64),
            "sha256": hash,
            "byteCount": 1,
            "mediaType": "audio/mpeg",
            "durationMilliseconds": 1_000,
            "generation": 0,
            "etag": "\"sha256-\(hash)-0\"",
            "intentID": "manual:fixture",
            "policyDigest": "fixture-policy",
            "preparedAtMilliseconds": 1,
            "chapters": [],
            "provenance": provenance,
        ]
        let object: [String: Any] = [
            "episodeID": entryID.rawValue,
            "serverSequence": sequence,
            "title": "Fixture episode",
            "publishedAtMilliseconds": 1,
            "durationMilliseconds": 700,
            "byteCount": 1,
            "decision": "selected",
            "eligibility": "eligible",
            "duplicateState": "clear",
            "duplicateMembers": [],
            "state": "ready",
            "tombstone": false,
            "revision": revision,
        ]
        return try JSONDecoder().decode(CloudCatalogItem.self,
            from: JSONSerialization.data(withJSONObject: object))
    }

    private func makeScope() throws -> PreparationAuthorityScope {
        try PreparationAuthorityScope(ownerID: "synthetic-owner", projectID: "fixture-project",
            producerID: "fixture-mac", feedID: "fixture-feed", epoch: 0)
    }
}
