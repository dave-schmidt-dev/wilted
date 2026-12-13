import Foundation
import XCTest
@testable import WiltedLibrary

final class PreparationAuthorityTests: XCTestCase {
    func testSharedSnapshotFixtureIsTypedBoundedAndOmitsPersonalHistory() throws {
        let snapshot = try loadSnapshot()
        try snapshot.validate()
        XCTAssertEqual(snapshot.recordCount, 7)
        let wire = String(decoding: try snapshot.wireData(), as: UTF8.self).lowercased()
        for field in ["finished", "retired", "removed", "completionreason", "removalreason", "title", "listenedseconds"] {
            XCTAssertFalse(wire.contains(field), "wire contains local history field: \(field)")
        }
        let episodes = snapshot.records.compactMap(\.episode)
        XCTAssertEqual(episodes.count, 5)
        XCTAssertTrue(episodes.contains(where: { $0.eligibility == .excluded }))
        XCTAssertTrue(episodes.contains(where: { $0.duplicateState == .held }))
    }

    func testEmptyFeedHasOnlyCursorAndPolicy() throws {
        let fixture = try loadFixture()
        let value = try XCTUnwrap(fixture["emptyFeedSnapshot"])
        let snapshot = try JSONDecoder().decode(PreparationAuthoritySnapshot.self, from: JSONSerialization.data(withJSONObject: value))
        XCTAssertEqual(snapshot.recordCount, 2)
        XCTAssertTrue(snapshot.records.allSatisfy { $0.kind != .episode })
    }

    func testReferencedDuplicateMemberCannotBeOmitted() throws {
        let source = try loadSnapshot()
        let reduced = source.records.filter { $0.id != "episode-b" }
        XCTAssertThrowsError(try PreparationAuthoritySnapshot(scope: source.scope, records: reduced))
    }

    func testSnapshotRecordPayloadIsCappedAtConstructionAndDecode() throws {
        let source = try loadSnapshot()
        let cursor = try XCTUnwrap(source.records.first(where: { $0.kind == .cursor }))
        let policy = try XCTUnwrap(source.records.first(where: { $0.kind == .policy }))
        let fingerprint = "sha256:" + String(repeating: "0", count: 64)
        var records = [cursor, policy]
        for index in 0..<2_200 {
            let id = String(format: "episode-%04d-", index) + String(repeating: "x", count: 467)
            let episode = try PreparationAuthorityEpisode(episodeID: id, fingerprint: fingerprint,
                                                           publishedAtMilliseconds: nil, durationMilliseconds: nil,
                                                           byteCount: nil, eligibility: .eligible, decision: .keep,
                                                           duplicateState: .none, duplicateMembers: [])
            records.append(.episode(episode))
        }
        records.sort { $0.id < $1.id }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let recordsData = try encoder.encode(records)
        XCTAssertGreaterThan(recordsData.count, PreparationAuthoritySnapshot.maximumRecordsPayloadBytes)
        XCTAssertLessThanOrEqual(records.count, PreparationAuthoritySnapshot.maximumRecordCount)
        XCTAssertThrowsError(try PreparationAuthoritySnapshot(scope: source.scope, records: records))

        let fixture = try loadFixture()
        var envelope = try XCTUnwrap(fixture["snapshot"] as? [String: Any])
        envelope["records"] = try JSONSerialization.jsonObject(with: recordsData)
        envelope["recordCount"] = records.count
        envelope["digest"] = "sha256:" + String(repeating: "0", count: 64)
        let oversizedWire = try JSONSerialization.data(withJSONObject: envelope)
        XCTAssertThrowsError(try JSONDecoder().decode(PreparationAuthoritySnapshot.self, from: oversizedWire))
    }

    func testSnapshotRebindingAtIntMaxRejectsWithoutEpochOverflow() throws {
        let source = try loadSnapshot()
        let maxScope = try PreparationAuthorityScope(ownerID: source.scope.ownerID,
                                                      projectID: source.scope.projectID,
                                                      producerID: source.scope.producerID,
                                                      feedID: source.scope.feedID, epoch: Int.max)
        let snapshot = try PreparationAuthoritySnapshot(scope: maxScope, records: source.records)
        XCTAssertThrowsError(try snapshot.rebinding(to: maxScope))
    }

    func testDecodeCannotBypassVersionScopeOrDigestValidation() throws {
        let fixture = try loadFixture()
        let source = try XCTUnwrap(fixture["snapshot"])
        var oldVersion = try XCTUnwrap(source as? [String: Any])
        oldVersion["schemaVersion"] = 0
        XCTAssertThrowsError(try JSONDecoder().decode(PreparationAuthoritySnapshot.self,
                                                       from: JSONSerialization.data(withJSONObject: oldVersion)))

        var badScope = try XCTUnwrap(source as? [String: Any])
        var scope = try XCTUnwrap(badScope["scope"] as? [String: Any])
        scope["protocolVersion"] = 2
        badScope["scope"] = scope
        XCTAssertThrowsError(try JSONDecoder().decode(PreparationAuthoritySnapshot.self,
                                                       from: JSONSerialization.data(withJSONObject: badScope)))

        var tampered = try XCTUnwrap(source as? [String: Any])
        tampered["recordCount"] = 8
        XCTAssertThrowsError(try JSONDecoder().decode(PreparationAuthoritySnapshot.self,
                                                       from: JSONSerialization.data(withJSONObject: tampered)))
    }

    func testRequestRejectsFieldsThatDoNotBelongToOperation() throws {
        let scope = try PreparationAuthorityScope(ownerID: "owner-a", projectID: "project-a", producerID: "mac-a", feedID: "feed-a", epoch: 0)
        XCTAssertThrowsError(try PreparationAuthorityRequest(operation: .status, scope: scope,
                                                               claimID: "unexpected-claim"))
    }

    func testScopeIdentifiersUseCloudProofAsciiAlphabetAndBounds() throws {
        XCTAssertNoThrow(try PreparationAuthorityScope(ownerID: "owner:1", projectID: "project._-1",
                                                         producerID: "mac-1", feedID: "feed:1", epoch: 0))
        let invalid = ["", "owner fixture", "feed/name", "café", String(repeating: "a", count: 513)]
        for candidate in invalid {
            XCTAssertThrowsError(try PreparationAuthorityScope(ownerID: candidate, projectID: "project-a",
                                                                 producerID: "mac-a", feedID: "feed-a", epoch: 0),
                                 "owner identifier: \(candidate.prefix(24))")
            XCTAssertThrowsError(try PreparationAuthorityScope(ownerID: "owner-a", projectID: candidate,
                                                                 producerID: "mac-a", feedID: "feed-a", epoch: 0),
                                 "project identifier: \(candidate.prefix(24))")
            XCTAssertThrowsError(try PreparationAuthorityScope(ownerID: "owner-a", projectID: "project-a",
                                                                 producerID: candidate, feedID: "feed-a", epoch: 0),
                                 "producer identifier: \(candidate.prefix(24))")
            XCTAssertThrowsError(try PreparationAuthorityScope(ownerID: "owner-a", projectID: "project-a",
                                                                 producerID: "mac-a", feedID: candidate, epoch: 0),
                                 "feed identifier: \(candidate.prefix(24))")
        }
    }

    func testPreparedRevisionIDMatchesCloudAsciiRule() throws {
        let source = try XCTUnwrap(loadSnapshot().records.compactMap(\.episode).first)
        func episode(preparedRevisionID: String?) throws -> PreparationAuthorityEpisode {
            try PreparationAuthorityEpisode(episodeID: source.episodeID, fingerprint: source.fingerprint,
                                             publishedAtMilliseconds: source.publishedAtMilliseconds,
                                             durationMilliseconds: source.durationMilliseconds,
                                             byteCount: source.byteCount, eligibility: source.eligibility,
                                             decision: source.decision, duplicateState: source.duplicateState,
                                             duplicateMembers: source.duplicateMembers,
                                             preparedRevisionID: preparedRevisionID)
        }
        XCTAssertNoThrow(try episode(preparedRevisionID: "rev-Az_09.:-"))
        for invalid in ["rev-ümlaut", "rev-a/b", "rev-", "rev-" + String(repeating: "a", count: 125)] {
            XCTAssertThrowsError(try episode(preparedRevisionID: invalid), invalid.prefix(24).description)
        }
    }

    func testLegacyConsentFieldsStayAbsentAndPreserveFixtureDigest() throws {
        let fixture = try loadFixture()
        let value = try XCTUnwrap(fixture["emptyFeedSnapshot"])
        let snapshot = try JSONDecoder().decode(PreparationAuthoritySnapshot.self,
                                                from: JSONSerialization.data(withJSONObject: value))
        XCTAssertEqual(snapshot.digest, "sha256:f716e1ce73ecd12003459793354d5b7f2ca0462daaafdfb233d5e9bafcb29d43")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.wireData()) as? [String: Any])
        let records = try XCTUnwrap(wire["records"] as? [[String: Any]])
        let policy = try XCTUnwrap(records.first(where: { $0["kind"] as? String == "policy" })?["policy"] as? [String: Any])
        for key in ["adFree", "removeSelfPromotion", "cloudLabellingApproved", "cloudLabelProvider"] {
            XCTAssertNil(policy[key], "legacy wire unexpectedly gained \(key)")
        }
    }

    func testFixtureConsentRoundTripsAndSurvivesSnapshotRebinding() throws {
        let scope = try PreparationAuthorityScope(ownerID: "owner-a", projectID: "project-a",
                                                  producerID: "mac-a", feedID: "feed-a", epoch: 0)
        let policy = try PreparationAuthorityPolicy(
            autoKeep: true, autoDownload: false, autoPrepare: true, keptLimit: 50, removeAds: true,
            timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil,
            adFree: false, removeSelfPromotion: false,
            cloudLabellingApproved: true, cloudLabelProvider: "fixture"
        )
        let snapshot = try PreparationAuthoritySnapshot(scope: scope, records: [
            .cursor(try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)), .policy(policy),
        ])
        let decoded = try JSONDecoder().decode(PreparationAuthoritySnapshot.self, from: snapshot.wireData())
        XCTAssertEqual(decoded, snapshot)
        let rebound = try decoded.rebinding(to: scope.advancingEpoch())
        let reboundPolicy = try XCTUnwrap(rebound.records.first(where: { $0.kind == .policy })?.policy)
        XCTAssertEqual(reboundPolicy.adFree, false)
        XCTAssertEqual(reboundPolicy.removeSelfPromotion, false)
        XCTAssertEqual(reboundPolicy.cloudLabellingApproved, true)
        XCTAssertEqual(reboundPolicy.cloudLabelProvider, "fixture")
    }

    func testFixtureConsentRejectsMissingContradictoryOrUnapprovedValues() throws {
        let base: [String: Any] = [
            "autoKeep": true, "autoDownload": false, "autoPrepare": true, "keptLimit": 50,
            "removeAds": true, "timezone": "UTC",
        ]
        let invalid: [[String: Any]] = [
            base.merging(["cloudLabelProvider": "fixture"]) { _, new in new },
            base.merging(["cloudLabellingApproved": true, "adFree": false]) { _, new in new },
            base.merging(["cloudLabellingApproved": true, "adFree": true,
                          "cloudLabelProvider": "fixture"]) { _, new in new },
            base.merging(["cloudLabellingApproved": true, "adFree": false,
                          "cloudLabelProvider": "other"]) { _, new in new },
            base.merging(["removeSelfPromotion": true, "removeAds": false]) { _, new in new },
            base.merging(["removeSelfPromotion": true, "adFree": true]) { _, new in new },
        ]
        for value in invalid {
            XCTAssertThrowsError(try JSONDecoder().decode(PreparationAuthorityPolicy.self,
                                                            from: JSONSerialization.data(withJSONObject: value)))
        }
    }

    func testFixtureConsentRejectsWrongTypesAndExplicitNulls() throws {
        let base: [String: Any] = [
            "autoKeep": true, "autoDownload": false, "autoPrepare": true, "keptLimit": 50,
            "removeAds": true, "timezone": "UTC",
        ]
        let malformed: [[String: Any]] = [
            base.merging(["adFree": "false"]) { _, new in new },
            base.merging(["removeSelfPromotion": NSNull()]) { _, new in new },
            base.merging(["cloudLabellingApproved": 1]) { _, new in new },
            base.merging(["cloudLabelProvider": NSNull()]) { _, new in new },
        ]
        for value in malformed {
            XCTAssertThrowsError(try JSONDecoder().decode(PreparationAuthorityPolicy.self,
                                                            from: JSONSerialization.data(withJSONObject: value)))
        }
    }

    private func loadSnapshot() throws -> PreparationAuthoritySnapshot {
        let fixture = try loadFixture()
        return try JSONDecoder().decode(PreparationAuthoritySnapshot.self,
                                        from: JSONSerialization.data(withJSONObject: try XCTUnwrap(fixture["snapshot"])))
    }

    private func loadFixture() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Server/tests/fixtures/authority.json"))) as? [String: Any])
    }
}
