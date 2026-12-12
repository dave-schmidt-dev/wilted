import Foundation
import SwiftData
import Testing
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

extension PodcastPreparationPipelineTests {
    @Test func importedReadyRevisionSurvivesReloadAndIgnoresLocalStaleness() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let imported = try await installCloudReadyFixture(fixture)
        try await recordCloudImport(imported, in: fixture)
        let failed = try PreparationStatus(
            stage: .failed, detail: "Synthetic reprocess failed", cancellable: false,
            terminalResult: PreparationTerminalResult(
                outcome: .failed,
                error: ProducerError(code: .failed, message: "Synthetic failure", retryable: true)
            ),
            emittedAt: Timestamp(Date())
        )
        try await fixture.store.record(preparation: PreparationJournalEntry(
            id: "podcast-prepare|newer-failure", itemID: fixture.episodeID,
            requestID: PodcastPreparationPipeline.requestID(for: fixture.episodeID), status: failed
        ))

        let reopened = try LocalLibraryStore(url: fixture.root.appendingPathComponent("library.sqlite"))
        let feedID = try ItemID.derivePodcastFeed(from: #require(URL(string: Fixture.feedAddress)))
        let unchanged = try await reopened.podcastEpisodesToPrepareAgain(
            restoringCutsOnFeeds: [feedID],
            labelledDigestInForce: { _, _ in "sha256:" + String(repeating: "f", count: 64) },
            preparationPolicyDigestsInForce: { _, _ in
                ("changed-policy", "other-policy")
            }
        )
        #expect(unchanged.isEmpty,
                "an unchanged cloud import stays excluded after reload, failed work, and local policy drift")

        let sameIntent = try CloudPreparationIntent(
            episodeID: fixture.episodeID, revisionID: imported.revisionID,
            intentID: imported.intentID, policyDigest: imported.policyDigest, reason: .policyChanged
        )
        let sameIntentRows = try await reopened.podcastEpisodesToPrepareAgain(
            cloudPreparationIntentInForce: { _, _ in sameIntent }
        )
        #expect(sameIntentRows.isEmpty)

        let changedIntent = try CloudPreparationIntent(
            episodeID: fixture.episodeID, revisionID: imported.revisionID,
            intentID: "manual:policy change|2", policyDigest: "sha256:" + String(repeating: "a", count: 64),
            reason: .policyChanged
        )
        let changedRows = try await reopened.podcastEpisodesToPrepareAgain(
            cloudPreparationIntentInForce: { _, _ in changedIntent }
        )
        #expect(changedRows.map(\.episodeID) == [fixture.episodeID])

        let reprocessIntent = try CloudPreparationIntent(
            episodeID: fixture.episodeID, revisionID: imported.revisionID,
            intentID: "manual:reprocess-2", policyDigest: imported.policyDigest, reason: .reprocess
        )
        let reprocessRows = try await reopened.podcastEpisodesToPrepareAgain(
            cloudPreparationIntentInForce: { _, _ in reprocessIntent }
        )
        #expect(reprocessRows.map(\.episodeID) == [fixture.episodeID])

        try await fixture.store.save(playback: try PlaybackState(
            itemID: fixture.episodeID, revisionID: imported.revisionID, sessionID: "session-cloud",
            sequence: 1, positionSeconds: 3, durationSeconds: 12, completed: false,
            intent: .progress, deviceID: "mac-fixture", updatedAt: Timestamp(Date())
        ))
        let refused = try await fixture.pipeline(Fixture.cuttingStub()).prepareAgain(
            candidate: try #require(reprocessRows.first),
            stage: { throw PodcastPreparationError.cancelled }
        )
        if case .refused(.noRecordOfRemovals) = refused {} else {
            Issue.record("a cloud import without an original mapping must refuse while playback has progress")
        }
    }

    @Test func wrongRevisionAndIncompleteOrConflictingImportsAreHeld() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let imported = try await installCloudReadyFixture(fixture)

        let wrongRevision = try CloudPreparationProvenance(
            episodeID: imported.episodeID,
            revisionID: RevisionID(rawValue: "rev-" + String(repeating: "0", count: 64)),
            intentID: "manual:wrong-revision-intent", policyDigest: imported.policyDigest,
            manifestSHA256: String(repeating: "b", count: 64)
        )
        try await recordCloudImport(wrongRevision, in: fixture)
        #expect(try await fixture.store.podcastEpisodesToPrepareAgain().isEmpty)

        let incomplete = try PreparationEvidence(
            kind: CloudPreparationProvenance.evidenceKind,
            fields: ["episodeID": imported.episodeID.rawValue]
        )
        try await recordEvidence(incomplete, for: fixture, markerID: "manual:incomplete-import",
                                 revisionID: imported.revisionID)
        #expect(try await fixture.store.podcastEpisodesToPrepareAgain().isEmpty)

        let conflict = try CloudPreparationProvenance(
            episodeID: imported.episodeID, revisionID: imported.revisionID,
            intentID: "manual:conflicting-intent", policyDigest: "sha256:" + String(repeating: "c", count: 64),
            manifestSHA256: String(repeating: "d", count: 64)
        )
        try await recordCloudImport(imported, in: fixture)
        try await recordCloudImport(conflict, in: fixture)
        #expect(try await fixture.store.podcastEpisodesToPrepareAgain().isEmpty)

        let malicious = try PreparationEvidence(
            kind: CloudPreparationProvenance.evidenceKind,
            fields: [
                "episodeID": "item-attacker-controlled",
                "revisionID": imported.revisionID.rawValue,
                "intentID": imported.intentID,
                "policyDigest": imported.policyDigest,
                "manifestSHA256": imported.manifestSHA256,
            ]
        )
        try await recordEvidence(malicious, for: fixture, markerID: "manual:malicious-import",
                                 revisionID: imported.revisionID)
        #expect(try await fixture.store.podcastEpisodesToPrepareAgain().isEmpty)
    }

    @Test func typedImportEvidenceRejectsUnknownKindsAndBadManifestHashes() async throws {
        let item = try ItemID(rawValue: "item-cloud-import-fixture")
        let revision = try RevisionID(rawValue: "rev-cloud-import-fixture")
        let provenance = try CloudPreparationProvenance(
            episodeID: item, revisionID: revision, intentID: "auto:" + String(repeating: "3", count: 64), policyDigest: "policy-1",
            manifestSHA256: String(repeating: "e", count: 64)
        )
        #expect(try CloudPreparationProvenance(evidence: provenance.makeEvidence()) == provenance)

        let unknown = try PreparationEvidence(kind: "cloud-preparation-import-v2", fields: [
            "episodeID": item.rawValue, "revisionID": revision.rawValue,
            "intentID": "auto:" + String(repeating: "3", count: 64),
            "policyDigest": "policy-1", "manifestSHA256": String(repeating: "e", count: 64),
        ])
        #expect(throws: (any Error).self) { try CloudPreparationProvenance(evidence: unknown) }
        #expect(throws: (any Error).self) {
            try CloudPreparationProvenance(
                episodeID: item, revisionID: revision, intentID: "manual:typed-2", policyDigest: "policy-2",
                manifestSHA256: "not-a-hash"
            )
        }
    }

    @Test func serverAutomaticAndManualIntentIDsHaveBoundedJournalKeys() throws {
        let item = try ItemID(rawValue: "item-cloud-intent-fixture")
        let revision = try RevisionID(rawValue: "rev-cloud-intent-fixture")
        let automaticID = "auto:" + String(repeating: "a", count: 64)
        let operation = String(repeating: "| ", count: 64)
        #expect(operation.unicodeScalars.count == 128)
        let manualID = "manual:" + operation

        for intentID in [automaticID, manualID] {
            let provenance = try CloudPreparationProvenance(
                episodeID: item, revisionID: revision, intentID: intentID,
                policyDigest: "policy", manifestSHA256: String(repeating: "f", count: 64)
            )
            let requestID = try CloudPreparationProvenance.importRequestID(
                episodeID: item, revisionID: revision, intentID: intentID
            )
            #expect(requestID.utf8.count < 512)
            #expect(requestID == "cloud-preparation-import-v1|\(item.rawValue)|\(revision.rawValue)|\(CloudPreparationProvenance.intentDigest(intentID))")
            let scope = try #require(CloudPreparationProvenance.importRequestScope(requestID))
            #expect(scope.kind == CloudPreparationProvenance.evidenceKind)
            #expect(scope.episodeID == item)
            #expect(scope.revisionID == revision.rawValue)
            #expect(scope.intentDigest == CloudPreparationProvenance.intentDigest(intentID))
            #expect(try CloudPreparationProvenance(evidence: provenance.makeEvidence()) == provenance)
        }

        for invalid in ["intent-legacy", "auto:abc", "manual:", "manual:" + String(repeating: "x", count: 129),
                        "manual:bad\nintent"] {
            #expect(throws: (any Error).self) {
                try CloudPreparationProvenance(
                    episodeID: item, revisionID: revision, intentID: invalid,
                    policyDigest: "policy", manifestSHA256: String(repeating: "f", count: 64)
                )
            }
        }

        let combiningAtBoundary = "manual:\u{0301}x"
        let decomposed = "manual:e\u{0301}"
        let composed = "manual:\u{00E9}"
        for intentID in [combiningAtBoundary, decomposed, composed] {
            _ = try CloudPreparationProvenance(
                episodeID: item, revisionID: revision, intentID: intentID,
                policyDigest: "policy", manifestSHA256: String(repeating: "f", count: 64)
            )
        }
        #expect(CloudPreparationProvenance.intentDigest(decomposed)
            != CloudPreparationProvenance.intentDigest(composed))
        let decomposedRequest = try CloudPreparationProvenance.importRequestID(
            episodeID: item, revisionID: revision, intentID: decomposed
        )
        let composedRequest = try CloudPreparationProvenance.importRequestID(
            episodeID: item, revisionID: revision, intentID: composed
        )
        #expect(decomposedRequest != composedRequest)
    }

    @Test func canonicallyEquivalentManualIDsStillRepresentDifferentIntents() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let imported = try await installCloudReadyFixture(fixture)
        let priorIntentID = "manual:e\u{0301}"
        let nextIntentID = "manual:\u{00E9}"
        #expect(priorIntentID == nextIntentID, "Swift String equality uses canonical equivalence")
        let priorProvenance = try CloudPreparationProvenance(
            episodeID: imported.episodeID, revisionID: imported.revisionID,
            intentID: priorIntentID, policyDigest: imported.policyDigest,
            manifestSHA256: imported.manifestSHA256
        )
        try await recordCloudImport(priorProvenance, in: fixture)
        let intent = try CloudPreparationIntent(
            episodeID: imported.episodeID, revisionID: imported.revisionID,
            intentID: nextIntentID, policyDigest: imported.policyDigest, reason: .reprocess
        )
        let candidates = try await fixture.store.podcastEpisodesToPrepareAgain(
            cloudPreparationIntentInForce: { _, _ in intent }
        )
        #expect(candidates.map(\.episodeID) == [fixture.episodeID])
    }

    @Test func malformedImportAfterLocalSuccessHoldsSelectorAndMaintenanceAfterReload() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let imported = try await installCloudReadyFixture(fixture)
        let localSuccess = try PreparationStatus(
            stage: .completed, detail: "Synthetic local ready success", cancellable: false,
            terminalResult: PreparationTerminalResult(outcome: .succeeded, revisionID: imported.revisionID),
            emittedAt: Timestamp(Date())
        )
        let localRequestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        try await fixture.store.record(preparation: PreparationJournalEntry(
            id: localRequestID + "|legacy-success", itemID: fixture.episodeID,
            requestID: localRequestID, status: localSuccess
        ))
        let incomplete = try PreparationEvidence(
            kind: CloudPreparationProvenance.evidenceKind,
            fields: ["episodeID": imported.episodeID.rawValue]
        )
        try await recordEvidence(incomplete, for: fixture, markerID: "manual:broken-marker",
                                 revisionID: imported.revisionID)

        let reopened = try LocalLibraryStore(url: fixture.root.appendingPathComponent("library.sqlite"))
        #expect(try await reopened.podcastEpisodesToPrepareAgain().isEmpty,
                "a corrupt import marker blocks the older same-revision local success")
        let blanket = PodcastPreparationInvalidationRule(
            id: "synthetic-blanket", consequence: .forceRedownload, applies: { _ in true }
        )
        let before = await reopened.preparationMaintenanceRowsRead
        let result = try await reopened.invalidateStalePodcastPreparations(
            currentFingerprint: "changed", rules: [blanket]
        )
        let rowsRead = await reopened.preparationMaintenanceRowsRead - before
        #expect(result == PodcastPreparationInvalidationResult())
        #expect(rowsRead < 32, "maintenance reads only bounded local generations plus import markers")
        #expect(try await reopened.requiresForcedRedownload(for: fixture.episodeID) == false)
    }

    @Test func lateMalformedImportMarkerSurvivesPagedMaintenanceLookup() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let imported = try await installCloudReadyFixture(fixture)
        let localSuccess = try PreparationStatus(
            stage: .completed, detail: "Synthetic local ready success", cancellable: false,
            terminalResult: PreparationTerminalResult(outcome: .succeeded, revisionID: imported.revisionID),
            emittedAt: Timestamp(Date())
        )
        let localRequestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        try await fixture.store.record(preparation: PreparationJournalEntry(
            id: localRequestID + "|legacy-success", itemID: fixture.episodeID,
            requestID: localRequestID, status: localSuccess
        ))

        let context = ModelContext(fixture.store.container)
        let harmlessMarker = try PreparationStatus(
            stage: .preparing, detail: "Synthetic unrelated import marker", cancellable: false,
            emittedAt: Timestamp(Date())
        )
        for index in 0..<4_103 {
            let episode = try ItemID(rawValue: "item-cloud-marker-\(index)")
            let revision = try RevisionID(rawValue: "rev-cloud-marker-\(index)")
            let requestID = try CloudPreparationProvenance.importRequestID(
                episodeID: episode, revisionID: revision, intentID: "manual:marker-\(index)"
            )
            context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(PreparationJournalEntry(
                id: "fixture-import-\(index)", itemID: episode, requestID: requestID, status: harmlessMarker
            )))
        }
        try context.save()

        let incomplete = try PreparationEvidence(
            kind: CloudPreparationProvenance.evidenceKind,
            fields: ["episodeID": imported.episodeID.rawValue]
        )
        try await recordEvidence(incomplete, for: fixture, markerID: "manual:late-corrupt-marker",
                                 revisionID: imported.revisionID)
        let reopened = try LocalLibraryStore(url: fixture.root.appendingPathComponent("library.sqlite"))
        let blanket = PodcastPreparationInvalidationRule(
            id: "synthetic-blanket", consequence: .forceRedownload, applies: { _ in true }
        )
        let before = await reopened.preparationMaintenanceRowsRead
        let result = try await reopened.invalidateStalePodcastPreparations(
            currentFingerprint: "changed", rules: [blanket]
        )
        let rowsRead = await reopened.preparationMaintenanceRowsRead - before
        #expect(rowsRead >= 4_104, "all pages include the late marker")
        #expect(result == PodcastPreparationInvalidationResult())
        #expect(try await reopened.requiresForcedRedownload(for: fixture.episodeID) == false)
    }

    private func installCloudReadyFixture(_ fixture: Fixture) async throws -> CloudPreparationProvenance {
        let bytes = Data("synthetic imported cloud audio".utf8)
        let contentHash = Fixture.contentHash(bytes)
        let revisionID = try await fixture.store.resolvePodcastRevision(
            itemID: fixture.episodeID, contentHash: contentHash
        )
        let directory = fixture.libraryDirectory.appendingPathComponent("PodcastAudio", isDirectory: true)
            .appendingPathComponent(fixture.episodeID.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let mediaURL = directory.appendingPathComponent(revisionID.rawValue + ".mp3")
        try bytes.write(to: mediaURL)
        let now = Timestamp(Date())
        let revision = try AudioRevision(
            itemID: fixture.episodeID, revisionID: revisionID, durationSeconds: 12,
            byteCount: Int64(bytes.count), contentHash: contentHash, mediaType: "audio/mpeg",
            createdAt: now, schemaVersion: 3
        )
        let transcript = try Transcript(
            itemID: fixture.episodeID, revisionID: revisionID, availability: .absent, updatedAt: now
        )
        let download = try PodcastDownload(
            episodeID: fixture.episodeID, status: .completed, bytesReceived: Int64(bytes.count),
            expectedByteCount: Int64(bytes.count), localURL: mediaURL, contentHash: contentHash,
            updatedAt: now
        )
        let policyDigest = "sha256:" + String(repeating: "1", count: 64)
        let outcome = PodcastPreparationOutcome(
            episodeID: fixture.episodeID, revisionID: revisionID, policyDigest: policyDigest,
            pipelineFingerprint: "linux-runtime-fixture", semanticVersion: "linux-parakeet-v1",
            producedAt: now
        )
        try await fixture.store.replaceReadyRevision(
            revision, mediaURL: mediaURL, transcript: transcript, download: download,
            superseding: fixture.revisionID, outcome: outcome
        )
        return try CloudPreparationProvenance(
            episodeID: fixture.episodeID, revisionID: revisionID,
            intentID: "auto:" + String(repeating: "4", count: 64),
            policyDigest: policyDigest, manifestSHA256: String(repeating: "2", count: 64)
        )
    }

    private func recordCloudImport(_ provenance: CloudPreparationProvenance,
                                   in fixture: Fixture) async throws {
        try await recordEvidence(provenance.makeEvidence(), for: fixture,
                                 markerID: provenance.intentID, revisionID: provenance.revisionID)
    }

    private func recordEvidence(_ evidence: PreparationEvidence,
                                for fixture: Fixture, markerID: String,
                                revisionID: RevisionID) async throws {
        let requestID = try CloudPreparationProvenance.importRequestID(
            episodeID: fixture.episodeID, revisionID: revisionID, intentID: markerID
        )
        let status = try PreparationStatus(
            stage: .preparing, detail: "Synthetic imported provenance", cancellable: false,
            emittedAt: Timestamp(Date()), evidence: evidence
        )
        try await fixture.store.record(preparation: PreparationJournalEntry(
            id: requestID + "|evidence", itemID: fixture.episodeID, requestID: requestID, status: status
        ))
    }
}
