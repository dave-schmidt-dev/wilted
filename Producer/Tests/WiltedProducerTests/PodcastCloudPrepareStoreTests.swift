import CryptoKit
import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Cloud prepare store and fencing")
struct PodcastCloudPrepareStoreTests {
    private static let firstID = "11111111-2222-4333-8444-555555555555"
    private static let secondID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    private static let baseTime = Date(timeIntervalSince1970: 1_700_000_500)

    private struct StoreHarness {
        let root: URL
        let store: LocalLibraryStore
        let feedID: ItemID
        let episodeID: ItemID
        let cloudConfig: PodcastCloudTranscriptionConfig

        init(keep: Bool = true) async throws {
            root = try PodcastPreparationPipelineTests.Fixture.temporaryDirectory()
            store = try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite"))
            cloudConfig = try PodcastPreparationPipelineTests.writeCloudConfig(in: root)
            let feedURL = try #require(URL(string: PodcastPreparationPipelineTests.Fixture.feedAddress))
            let enclosureURL = try #require(URL(string: "https://cdn.example.test/store-ep.mp3"))
            feedID = try ItemID.derivePodcastFeed(from: feedURL)
            episodeID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "store-1", enclosureURL: enclosureURL)
            try await store.save(feed: PodcastFeed(
                itemID: feedID, canonicalURL: feedURL, title: "Store Show",
                createdAt: Timestamp(PodcastCloudPrepareStoreTests.baseTime)))
            try await store.save(episode: PodcastEpisode(
                itemID: episodeID, feedID: feedID, feedURL: feedURL, rssGUID: "store-1",
                title: "Store Episode", enclosureURL: enclosureURL, enclosureMediaType: "audio/mpeg",
                createdAt: Timestamp(PodcastCloudPrepareStoreTests.baseTime)))
            if keep {
                _ = try await store.save(episodeDecision: EpisodeDecisionRecord(
                    episodeID: episodeID, decision: .keep, source: .manual,
                    decidedAt: Timestamp(PodcastCloudPrepareStoreTests.baseTime)))
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func cloudPolicy(requestID: String = PodcastCloudPrepareStoreTests.firstID) -> PodcastPreparationPolicySnapshot {
            PodcastPreparationPolicySnapshot(
                transcriptPolicy: .alwaysTranscribe, transcriptionModel: .cloud,
                cloudTranscription: cloudConfig, removeAds: true
            ).withCloudRequest(PodcastCloudRequestMark(
                requestID: requestID, adFinding: .requested, spelling: .off))
        }

        func pipeline() -> PodcastPreparationPipeline {
            PodcastPreparationPipeline(
                store: store, workDirectory: root.appendingPathComponent("Work", isDirectory: true),
                runner: WorkerStub(response: ["ok": true]), now: { PodcastCloudPrepareStoreTests.baseTime })
        }

        func makePreparedArtifacts(bytes: Data = Data("cloud-mp3-bytes".utf8)) async throws -> (
            revision: AudioRevision, mediaURL: URL, transcript: Transcript,
            download: PodcastDownload, outcome: PodcastPreparationOutcome
        ) {
            let hash = "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let revID = try await store.resolvePodcastRevision(itemID: episodeID, contentHash: hash)
            let dir = store.mediaDirectory
                .appendingPathComponent("PodcastAudio", isDirectory: true)
                .appendingPathComponent(episodeID.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let mediaURL = dir.appendingPathComponent(revID.rawValue + ".mp3")
            try bytes.write(to: mediaURL)
            let ts = Timestamp(PodcastCloudPrepareStoreTests.baseTime)
            let revision = try AudioRevision(
                itemID: episodeID, revisionID: revID, durationSeconds: 12,
                byteCount: Int64(bytes.count), contentHash: hash, mediaType: "audio/mpeg",
                createdAt: ts, schemaVersion: 3)
            let transcript = try Transcript(
                itemID: episodeID, revisionID: revID, availability: .available,
                text: "Hello world.", timing: .aligned,
                cues: [try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Hello world.")],
                updatedAt: ts)
            let download = try PodcastDownload(
                episodeID: episodeID, status: .completed, bytesReceived: Int64(bytes.count),
                expectedByteCount: Int64(bytes.count), localURL: mediaURL, contentHash: hash, updatedAt: ts)
            let outcome = PodcastPreparationOutcome(
                episodeID: episodeID, revisionID: revID, policyDigest: "sha256:" + String(repeating: "1", count: 64),
                pipelineFingerprint: PodcastPreparationPipeline.semanticFingerprintResolution,
                semanticVersion: PodcastPreparationPipeline.semanticVersion, producedAt: ts)
            return (revision, mediaURL, transcript, download, outcome)
        }
    }

    @Test func snapshotWithNilCloudRequestEncodesIdenticallyAndUnknownMarkFailsOnlyMarkDecode() throws {
        let dir = try PodcastPreparationPipelineTests.Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try PodcastPreparationPipelineTests.writeCloudConfig(in: dir)

        let baseline = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(baseline)
        #expect(String(decoding: encoded, as: UTF8.self) == #"{"removeAds":true,"transcriptPolicy":"bestAvailable"}"#)

        // resolvedForRun keeps cloudRequest only when resolved model is .cloud.
        let mark = PodcastCloudRequestMark(requestID: Self.firstID, adFinding: .requested, spelling: .local)
        let cloud = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .alwaysTranscribe, transcriptionModel: .cloud,
            cloudTranscription: config, removeAds: true).withCloudRequest(mark)
        #expect(cloud.resolvedForRun(
            transcriptionModel: .cloud, precision: .sixteenBit, cloudTranscription: config).cloudRequest == mark)
        #expect(cloud.resolvedForRun(
            transcriptionModel: .parakeet, precision: .sixteenBit, cloudTranscription: config).cloudRequest == nil)

        // Direct decode of mark with unknown enum fails; snapshot decode drops only the mark.
        let badMarkJSON = Data(#"{"requestID":"11111111-2222-4333-8444-555555555555","adFinding":"future-mode","spelling":"off"}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(PodcastCloudRequestMark.self, from: badMarkJSON)
        }
        var snapshotObject = try #require(try JSONSerialization.jsonObject(with: try encoder.encode(cloud)) as? [String: Any])
        snapshotObject["cloudRequest"] = try JSONSerialization.jsonObject(with: badMarkJSON)
        let badSnapshotData = try JSONSerialization.data(withJSONObject: snapshotObject)
        let decoded = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: badSnapshotData)
        #expect(decoded.transcriptionModel == .cloud)
        #expect(decoded.cloudRequest == nil)
        #expect(PodcastPreparationPolicySnapshot.hasUnreadableCloudRequest(in: badSnapshotData))
    }

    @Test func rebindCloudRequestSwapsIDOnlyWhenPendingWithOldIDAndPreservesMetadata() async throws {
        let harness = try await StoreHarness()
        defer { harness.remove() }
        let firstPolicy = harness.cloudPolicy(requestID: Self.firstID)
        let secondPolicy = harness.cloudPolicy(requestID: Self.secondID)
        let issued = try await harness.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: harness.episodeID.rawValue,
            policySnapshot: try JSONEncoder().encode(firstPolicy),
            requestedAt: Timestamp(Self.baseTime))

        let pipeline = harness.pipeline()
        let wrongOld = try await pipeline.rebindCloudRequest(
            episodeID: harness.episodeID, old: Self.secondID, new: Self.secondID,
            policy: secondPolicy, at: Timestamp(Self.baseTime.addingTimeInterval(10)))
        #expect(!wrongOld)

        let swapped = try await pipeline.rebindCloudRequest(
            episodeID: harness.episodeID, old: Self.firstID, new: Self.secondID,
            policy: secondPolicy, at: Timestamp(Self.baseTime.addingTimeInterval(20)))
        #expect(swapped)

        let afterSwap = try #require(try await harness.store.workTicket(
            kind: .podcastPreparation, subjectID: harness.episodeID.rawValue))
        #expect(afterSwap.requestSequence == issued.requestSequence)
        #expect(afterSwap.attemptCount == issued.attemptCount)
        #expect(afterSwap.requestedAt == issued.requestedAt)
        let decodedPolicy = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: try #require(afterSwap.policySnapshot))
        #expect(decodedPolicy.cloudRequest?.requestID == Self.secondID)

        // old == new refreshes the snapshot.
        let refreshedPolicy = secondPolicy.withCloudRequest(
            PodcastCloudRequestMark(requestID: Self.secondID, adFinding: .adRemovalOff, spelling: .off))
        #expect(try await pipeline.rebindCloudRequest(
            episodeID: harness.episodeID, old: Self.secondID, new: Self.secondID,
            policy: refreshedPolicy, at: Timestamp(Self.baseTime.addingTimeInterval(30))))
        let listed = try await harness.store.cloudRequestTickets()
        #expect(listed.count == 1)
        #expect(listed.first?.episodeID == harness.episodeID)
        #expect(listed.first?.requestID == Self.secondID)

        // Cancelled ticket refuses rebind and disappears from cloudRequestTickets().
        _ = try await harness.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: harness.episodeID.rawValue,
            to: .cancelled, at: Timestamp(Self.baseTime.addingTimeInterval(40)))
        #expect(try await !pipeline.rebindCloudRequest(
            episodeID: harness.episodeID, old: Self.secondID, new: Self.firstID,
            policy: firstPolicy, at: Timestamp(Self.baseTime.addingTimeInterval(50))))
        #expect(try await harness.store.cloudRequestTickets().isEmpty)
    }

    @Test func lateCancelledReplacedSkippedOrAlreadyDownloadedSaveIsRejected() async throws {
        // 1. Cancelled ticket rejects save.
        let cancelled = try await StoreHarness()
        defer { cancelled.remove() }
        try await cancelled.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: cancelled.episodeID.rawValue,
            policySnapshot: try JSONEncoder().encode(cancelled.cloudPolicy(requestID: Self.firstID)),
            requestedAt: Timestamp(Self.baseTime))
        _ = try await cancelled.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: cancelled.episodeID.rawValue,
            to: .cancelled, at: Timestamp(Self.baseTime.addingTimeInterval(5)))
        let cancelledArtifacts = try await cancelled.makePreparedArtifacts()
        await #expect(throws: PodcastCloudSaveError.superseded) {
            try await cancelled.store.saveCloudPrepared(
                requestID: Self.firstID, revision: cancelledArtifacts.revision,
                mediaURL: cancelledArtifacts.mediaURL, transcript: cancelledArtifacts.transcript,
                download: cancelledArtifacts.download, outcome: cancelledArtifacts.outcome,
                at: Timestamp(Self.baseTime))
        }
        #expect(try await cancelled.store.readyRevision(for: cancelled.episodeID) == nil)

        // 2. Replaced request ID rejects the old ID and accepts the new ID.
        let replaced = try await StoreHarness()
        defer { replaced.remove() }
        try await replaced.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: replaced.episodeID.rawValue,
            policySnapshot: try JSONEncoder().encode(replaced.cloudPolicy(requestID: Self.firstID)),
            requestedAt: Timestamp(Self.baseTime))
        #expect(try await replaced.store.rebindCloudRequest(
            episodeID: replaced.episodeID, old: Self.firstID, new: Self.secondID,
            policy: replaced.cloudPolicy(requestID: Self.secondID),
            at: Timestamp(Self.baseTime.addingTimeInterval(5))))
        let replacedArtifacts = try await replaced.makePreparedArtifacts()
        await #expect(throws: PodcastCloudSaveError.superseded) {
            try await replaced.store.saveCloudPrepared(
                requestID: Self.firstID, revision: replacedArtifacts.revision,
                mediaURL: replacedArtifacts.mediaURL, transcript: replacedArtifacts.transcript,
                download: replacedArtifacts.download, outcome: replacedArtifacts.outcome,
                at: Timestamp(Self.baseTime))
        }
        #expect(try await replaced.store.readyRevision(for: replaced.episodeID) == nil)

        // 3. Skipped / retired episode rejects save.
        let skipped = try await StoreHarness()
        defer { skipped.remove() }
        try await skipped.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: skipped.episodeID.rawValue,
            policySnapshot: try JSONEncoder().encode(skipped.cloudPolicy(requestID: Self.firstID)),
            requestedAt: Timestamp(Self.baseTime))
        _ = try await skipped.store.retireEpisodes(
            [skipped.episodeID], at: Timestamp(Self.baseTime.addingTimeInterval(5)), asOwnerChoice: true)
        let skippedArtifacts = try await skipped.makePreparedArtifacts()
        await #expect(throws: PodcastCloudSaveError.superseded) {
            try await skipped.store.saveCloudPrepared(
                requestID: Self.firstID, revision: skippedArtifacts.revision,
                mediaURL: skippedArtifacts.mediaURL, transcript: skippedArtifacts.transcript,
                download: skippedArtifacts.download, outcome: skippedArtifacts.outcome,
                at: Timestamp(Self.baseTime))
        }
        #expect(try await skipped.store.readyRevision(for: skipped.episodeID) == nil)

        // 4. Already downloaded / newer audio rejects save.
        let downloaded = try await StoreHarness()
        defer { downloaded.remove() }
        try await downloaded.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: downloaded.episodeID.rawValue,
            policySnapshot: try JSONEncoder().encode(downloaded.cloudPolicy(requestID: Self.firstID)),
            requestedAt: Timestamp(Self.baseTime))
        let existing = try await downloaded.makePreparedArtifacts(bytes: Data("local-download".utf8))
        try await downloaded.store.finalizePodcastDownload(
            revision: existing.revision, mediaURL: existing.mediaURL, download: existing.download)
        let lateCloud = try await downloaded.makePreparedArtifacts(bytes: Data("late-cloud".utf8))
        await #expect(throws: PodcastCloudSaveError.superseded) {
            try await downloaded.store.saveCloudPrepared(
                requestID: Self.firstID, revision: lateCloud.revision,
                mediaURL: lateCloud.mediaURL, transcript: lateCloud.transcript,
                download: lateCloud.download, outcome: lateCloud.outcome,
                at: Timestamp(Self.baseTime))
        }
        #expect(try await downloaded.store.readyRevision(for: downloaded.episodeID)?.revision == existing.revision)
    }

    @Test func saveCloudResultRejectsUnreadableMarkAndNonHTTPSCloudRequest() async throws {
        let harness = try await StoreHarness()
        defer { harness.remove() }
        let encoder = JSONEncoder()
        var obj = try #require(try JSONSerialization.jsonObject(
            with: try encoder.encode(harness.cloudPolicy(requestID: Self.firstID))) as? [String: Any])
        obj["cloudRequest"] = ["requestID": Self.firstID, "adFinding": "unknown-value", "spelling": "off"]
        try await harness.store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: harness.episodeID.rawValue,
            policySnapshot: try JSONSerialization.data(withJSONObject: obj),
            requestedAt: Timestamp(Self.baseTime))

        let tempAudio = harness.root.appendingPathComponent("late.mp3")
        try Data("audio".utf8).write(to: tempAudio)
        let answer = try JSONSerialization.data(withJSONObject: [
            "ok": true, "operation": "cloud-collect", "protocolVersion": 2,
            "requestID": Self.firstID, "audioPath": tempAudio.path, "result": [:],
        ])
        await #expect(throws: PodcastCloudSaveError.malformed) {
            _ = try await harness.pipeline().saveCloudResult(
                episodeID: harness.episodeID, requestID: Self.firstID, answer: answer)
        }
        #expect(!FileManager.default.fileExists(atPath: tempAudio.path))

        // Credential-bearing / non-public HTTPS enclosure URL is rejected by cloudRequest.
        let insecureURL = try #require(URL(string: "https://user:secret@cdn.example.test/insecure.mp3"))
        let feedURL = try #require(URL(string: PodcastPreparationPipelineTests.Fixture.feedAddress))
        let insecureID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "http-1",
            enclosureURL: try #require(URL(string: "https://cdn.example.test/http-1.mp3")))
        try await harness.store.save(episode: PodcastEpisode(
            itemID: insecureID, feedID: harness.feedID, feedURL: feedURL, rssGUID: "http-1",
            title: "Insecure", enclosureURL: insecureURL, enclosureMediaType: "audio/mpeg",
            createdAt: Timestamp(Self.baseTime)))
        await #expect(throws: PodcastDownloadCoordinatorError.invalidURL) {
            _ = try await harness.pipeline().cloudRequest(
                episodeID: insecureID, requestID: Self.firstID,
                policy: harness.cloudPolicy(requestID: Self.firstID), audioSeconds: 60, cloudConsent: true)
        }

        // Non-cloud policy and unconfigured cloud policy are rejected by cloudRequest.
        let localPolicy = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        await #expect(throws: PodcastPreparationError.self) {
            _ = try await harness.pipeline().cloudRequest(
                episodeID: harness.episodeID, requestID: Self.firstID,
                policy: localPolicy, audioSeconds: 60, cloudConsent: true)
        }
        let unconfiguredCloud = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .alwaysTranscribe, transcriptionModel: .cloud, removeAds: true)
        await #expect(throws: PodcastPreparationError.self) {
            _ = try await harness.pipeline().cloudRequest(
                episodeID: harness.episodeID, requestID: Self.firstID,
                policy: unconfiguredCloud, audioSeconds: 60, cloudConsent: true)
        }
    }

    @Test func cloudRequestTruncatesLongNotesOnCharacterBoundary() async throws {
        let harness = try await StoreHarness()
        defer { harness.remove() }
        // Multi-scalar emoji (7 scalars) straddling the 32,768-scalar notes limit.
        let longNotes = String(repeating: "b", count: 32_766) + "👨‍👩‍👧‍👦"
        let feedURL = try #require(URL(string: PodcastPreparationPipelineTests.Fixture.feedAddress))
        let enclosureURL = try #require(URL(string: "https://cdn.example.test/long.mp3"))
        let longID = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "long-1", enclosureURL: enclosureURL)
        try await harness.store.save(episode: PodcastEpisode(
            itemID: longID, feedID: harness.feedID, feedURL: feedURL, rssGUID: "long-1",
            title: "Long Notes Episode", enclosureURL: enclosureURL, enclosureMediaType: "audio/mpeg",
            notes: longNotes, createdAt: Timestamp(Self.baseTime)))
        let start = try await harness.pipeline().cloudRequest(
            episodeID: longID, requestID: Self.firstID,
            policy: harness.cloudPolicy(requestID: Self.firstID), audioSeconds: 60, cloudConsent: false)
        let root = try #require(try JSONSerialization.jsonObject(with: start.prepareRequest) as? [String: Any])
        let options = try #require(root["options"] as? [String: Any])
        let sentNotes = try #require(options["episodeNotes"] as? String)
        #expect(sentNotes.unicodeScalars.count == 32_766)
    }
}
