import CryptoKit
import Foundation
import WiltedDomain
@testable import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class CloudIntentTests: XCTestCase {
    func testCloudDecisionJournalRecordsOnlyTheMethodThatQueuedEachIntent() async throws {
        let rig = try await CloudJourneyRig.make(episodeIDs: ["cloud-a", "cloud-b"])
        defer { rig.tearDown() }
        let journalURL = rig.root.appendingPathComponent("decisions.log")
        rig.model.journal = LibraryJournal(url: journalURL, logLine: { _ in })
        let completed = rig.episodeID("cloud-a")
        let removed = rig.episodeID("cloud-b")
        await rig.api.setOnline(false)
        await rig.model.decide(.markDone, entryID: completed, requiresOffer: false, silent: true, origin: .markPlayedOut)
        await rig.model.decide(.markDone, entryID: completed, requiresOffer: false, origin: .voiceTarget)
        await rig.model.decide(.removeFromLarder, entryID: removed, requiresOffer: false, origin: .episodeRow)
        let lines = try String(contentsOf: journalURL, encoding: .utf8).split(separator: "\n")
            .filter { $0.contains("decision-begun") }
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.first?.hasSuffix(
            "action=markDone item=\(PlaybackJournalRecord.itemTag(completed)) method=markPlayedOut silent=true") == true)
        XCTAssertTrue(lines.last?.hasSuffix(
            "action=removeFromLarder item=\(PlaybackJournalRecord.itemTag(removed)) method=episodeRow silent=false") == true)
        XCTAssertFalse(lines.contains { $0.contains("cloud-a") || $0.contains("cloud-b") || $0.contains("voiceTarget") })
    }

    func testPendingCompletionAndRemovalHideStaleMacRowsThenReplayAndRejectByRevision() async throws {
        let rig = try await CloudJourneyRig.make(episodeIDs: ["cloud-a", "cloud-b"])
        defer { rig.tearDown() }
        let completedID = rig.episodeID("cloud-a")
        let removedID = rig.episodeID("cloud-b")
        let replacement = try CloudJourneyEpisode(rawID: "cloud-b", bytes: Data(repeating: 42, count: 9_001))

        await rig.api.setOnline(false)
        await rig.model.decideCloud(.markDone, entryID: completedID, requiresOffer: false)
        await rig.model.decideCloud(.removeFromLarder, entryID: removedID, requiresOffer: false)
        XCTAssertFalse(rig.model.cloudSupplementalRows.contains { $0.id == completedID })
        XCTAssertFalse(rig.model.cloudSupplementalRows.contains { $0.id == removedID })
        let savedIntents = try await rig.delivery.pendingIntents()
        XCTAssertEqual(savedIntents.map(\.entryID), [completedID, removedID])

        try await rig.publishStaleMacRows(["cloud-a", "cloud-b"])
        await rig.model.refresh()
        XCTAssertFalse(rig.model.queued.contains { $0.id == completedID },
                       "A stale Mac copy cannot reappear while completion is pending offline.")
        XCTAssertFalse(rig.model.queued.contains { $0.id == removedID },
                       "A stale Mac copy cannot reappear while removal is pending offline.")

        try await rig.api.replaceEpisode("cloud-b", bytes: replacement.bytes)
        await rig.api.setOnline(true)
        try await rig.refreshCloudLarderUntil {
            rig.model.cloudState.managedItem(completedID)?.state == .completed
                && rig.model.cloudState.managedItem(removedID)?.revisionID == replacement.revision
        }

        XCTAssertFalse(rig.model.queued.contains { $0.id == completedID },
                       "The accepted completion receipt dominates the stale Mac row.")
        XCTAssertTrue(rig.model.queued.contains { $0.id == removedID },
                      "A rejection for the old revision releases only that stale Mac row.")
        XCTAssertEqual(rig.model.cloudState.managedItem(removedID)?.revisionID, replacement.revision)
        XCTAssertTrue(rig.model.cloudState.pendingIntents.isEmpty)

        let accepted = try XCTUnwrap(rig.model.cloudState.receipts.values.first {
            $0.entryID == completedID && $0.kind == .completed
        })
        XCTAssertEqual(accepted.resultCode, "accepted")
        let beforeReplay = await rig.api.metricsSnapshot()
        let repeated = try CloudListenerIntent(scope: rig.scope, operationID: accepted.operationID,
            entryID: accepted.entryID, revisionID: accepted.revisionID, kind: accepted.kind,
            expectedEpoch: accepted.expectedEpoch)
        let replayID = try await rig.delivery.queueIntent(repeated)
        XCTAssertEqual(replayID, accepted.operationID)
        let replayed = try await rig.delivery.deliverPendingIntents()
        XCTAssertTrue(replayed.contains(accepted), "A durable accepted receipt makes requeue idempotent.")
        let afterReplay = await rig.api.metricsSnapshot()
        XCTAssertEqual(afterReplay.intentRequests, beforeReplay.intentRequests,
                       "Replaying a saved operation does not submit a second server intent.")
        try await rig.refreshCloudLarderUntil {
            rig.model.cloudState.managedItem(completedID)?.state == .completed
        }
        XCTAssertEqual(rig.model.cloudState.managedItem(completedID)?.state, .completed)
        XCTAssertFalse(rig.model.queued.contains { $0.id == completedID },
                       "The authoritative tombstone continues to dominate stale Mac rows.")
        let rejection = try XCTUnwrap(rig.model.cloudState.receipts.values.first {
            $0.entryID == removedID && $0.kind == .removed
        })
        XCTAssertEqual(rejection.resultCode, "revision_unavailable")
        XCTAssertEqual(afterReplay.invalidProofs, 0)
    }
}

enum CloudJourneyProofVerifier {
    static func hasValidProof(_ request: CloudHTTPRequest, scope: PreparationAuthorityScope,
                             signingPublicKey: Data) -> Bool {
        guard header("authorization", in: request) == "Bearer synthetic-token",
              let encodedProof = header("x-wilted-proof", in: request),
              let proofData = decodeBase64URL(encodedProof),
              let proof = try? JSONDecoder().decode(CloudJourneySignedProof.self, from: proofData),
              let requestScope = try? JSONDecoder().decode(CloudJourneyScopedRequest.self, from: request.body).scope,
              requestScope == scope,
              proof.apiVersion == 1, proof.method == "POST",
              proof.origin == CloudDeviceProof.origin, proof.route == request.path,
              proof.deviceID == "synthetic-iphone", proof.ownerID == scope.ownerID,
              proof.projectID == scope.projectID, proof.producerID == scope.producerID,
              proof.feedID == scope.feedID, proof.epoch == scope.epoch,
              proof.bodySHA256 == digest(request.body),
              proof.range == (header("range", in: request) ?? "-"),
              let signature = decodeBase64URL(proof.signature), signature.count == 64,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: signingPublicKey) else {
            return false
        }
        return publicKey.isValidSignature(signature, for: proof.signingBytes)
    }

    private static func header(_ name: String, in request: CloudHTTPRequest) -> String? {
        request.headers.first { $0.name.lowercased() == name }?.value
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        let normalized = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padded = normalized + String(repeating: "=", count: (4 - normalized.count % 4) % 4)
        return Data(base64Encoded: padded)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private struct CloudJourneyScopedRequest: Decodable {
    let scope: PreparationAuthorityScope
}

private struct CloudJourneySignedProof: Decodable {
    let apiVersion: Int
    let bodySHA256: String
    let deviceID: String
    let epoch: Int
    let expiresAt: Int64
    let feedID: String
    let method: String
    let nonce: String
    let origin: String
    let ownerID: String
    let projectID: String
    let producerID: String
    let range: String
    let route: String
    let signature: String

    var signingBytes: Data {
        let values = ["wilted-device-proof-v1", method, origin, route, bodySHA256, range,
                      String(apiVersion), deviceID, ownerID, projectID, producerID, feedID,
                      String(epoch), nonce, String(expiresAt)]
        return Data(values.joined(separator: "\n").utf8)
    }
}
