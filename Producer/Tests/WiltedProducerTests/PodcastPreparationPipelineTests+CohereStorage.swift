import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// A Cohere job must never commit a transcript that lost a cue to Swift's storage limits, and a saved
/// job naming a model this build does not know must fail instead of running as Parakeet.
extension PodcastPreparationPipelineTests {
    /// The worker's copy of Swift's transcript storage limits, read from its constants file.
    static func workerStorageLimits() throws -> [String: Int] {
        let workers = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Workers/wilted_worker/constants.py")
        let source = try String(contentsOf: workers, encoding: .utf8)
        var limits: [String: Int] = [:]
        for line in source.split(separator: "\n") where line.hasPrefix("SWIFT_") {
            let parts = line.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, let value = Int(parts[1]) { limits[parts[0]] = value }
        }
        return limits
    }

    private static func cohereResponse(audioPath: String, oversizedCue: Bool) -> [String: Any] {
        let long = String(repeating: "a", count: TranscriptCue.maximumTextUTF8Bytes + 1)
        let cues: [[String: Any]] = [
            ["startSeconds": 0.0, "endSeconds": 3.0, "text": "Kept words."],
            ["startSeconds": 3.0, "endSeconds": 6.0, "text": oversizedCue ? long : "More words."],
        ]
        return ["ok": true, "timing": "aligned", "audioPath": audioPath, "audioChanged": false,
                "durationSeconds": 12, "text": "Kept words. More words.", "cues": cues, "removedSeconds": 0.0,
                "adSegments": [[String: Any]](), "keepIntervals": [[String: Any]]()]
    }

    @Test func theWorkersCopyOfTheStorageLimitsMatchesSwift() throws {
        let limits = try Self.workerStorageLimits()
        #expect(limits["SWIFT_CUE_TEXT_MAX_UTF8_BYTES"] == TranscriptCue.maximumTextUTF8Bytes)
        #expect(limits["SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES"] == Transcript.maximumTextUTF8Bytes)
        #expect(limits["SWIFT_TRANSCRIPT_MAX_CUE_COUNT"] == Transcript.maximumCueCount)
        #expect(limits["SWIFT_TRANSCRIPT_CUES_MAX_ENCODED_BYTES"] == Transcript.maximumCuesEncodedBytes)
        #expect(limits.count == 4)
    }

    @Test func aFirstCohereRunRefusesToCommitWhenSwiftDroppedACue() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let worker = WorkerStub(response: Self.cohereResponse(audioPath: fixture.audioURL.path, oversizedCue: true))
        do {
            _ = try await fixture.pipeline(worker).prepare(
                episodeID: fixture.episodeID, policy: cohereSnapshot(removeAds: false))
            Issue.record("a dropped Cohere cue must fail the preparation")
        } catch PodcastPreparationError.workerFailed(let code, _) {
            #expect(code == "cohere-untimed-transcript")
        }
        #expect(try await fixture.store.transcript(for: fixture.episodeID, revisionID: fixture.revisionID) == nil)
    }

    @Test func aPrepareAgainThatLosesACueKeepsThePreviousCompleteTranscript() async throws {
        let fixture = try await Fixture(labelled: true)
        defer { fixture.remove() }
        let old = try await fixture.pipeline(Fixture.cuttingStub(), engineVersion: Self.olderEngine)
            .prepare(episodeID: fixture.episodeID)
        let before = try #require(
            try await fixture.store.transcript(for: fixture.episodeID, revisionID: old.revision.revisionID))
        let target = try #require(try await fixture.store.podcastEpisodesToPrepareAgain().first)
        let staged = try fixture.staged(Fixture.originalBody)
        let worker = WorkerStub(response: Self.cohereResponse(audioPath: staged.url.path, oversizedCue: true))
        do {
            _ = try await fixture.pipeline(worker).prepareAgain(
                candidate: target, stage: { staged }, policy: cohereSnapshot(removeAds: false))
            Issue.record("a dropped Cohere cue must fail the re-preparation")
        } catch PodcastPreparationError.workerFailed(let code, _) {
            #expect(code == "cohere-untimed-transcript")
        }
        let ready = try #require(try await fixture.store.readyRevision(for: fixture.episodeID))
        #expect(ready.revision.revisionID == old.revision.revisionID)
        let after = try #require(
            try await fixture.store.transcript(for: fixture.episodeID, revisionID: old.revision.revisionID))
        #expect(after == before)
        #expect(!(after.cues ?? []).isEmpty)
    }

    @Test func aSavedJobNamingAnUnknownModelFailsBeforeAnyWorkerCallAndAnAbsentKeyStillReadsAsParakeet() async throws {
        let future = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"some-future-model","transcriptionModelRevision":"abc123","removeAds":false}"#.utf8))
        #expect(future.unrecognizedTranscriptionModel == "some-future-model")
        let again = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: JSONEncoder().encode(future))
        #expect(again == future, "the unknown name survives a round trip")

        let legacy = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","removeAds":false}"#.utf8))
        #expect(legacy.transcriptionModel == .parakeet)
        #expect(legacy.unrecognizedTranscriptionModel == nil)

        for removeAds in [true, false] {
            let fixture = try await Fixture(labelled: removeAds)
            defer { fixture.remove() }
            let worker = WorkerStub(response: Fixture.cuttingStubResponse(), writesCutAudio: Fixture.cuttingAudio)
            let json = #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"some-future-model","transcriptionModelRevision":"abc123","removeAds":\#(removeAds)}"#
            let policy = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(json.utf8))
            do {
                _ = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, policy: policy)
                Issue.record("an unknown model must fail the preparation")
            } catch PodcastPreparationError.workerFailed(let code, _) {
                #expect(code == "transcription-model-unsupported")
            }
            #expect(try await worker.allRequests().isEmpty, "no worker call, so no cache read")
        }
    }
}
