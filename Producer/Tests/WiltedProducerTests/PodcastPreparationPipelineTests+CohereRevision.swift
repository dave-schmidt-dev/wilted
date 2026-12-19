import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// A Cohere job is bound to the revision it was admitted under. A pin that moves while the job
/// waits must stop it before cues reach the labeller or a cut is requested under another revision.
extension PodcastPreparationPipelineTests {
    static let staleRevision = "0000000000000000000000000000000000000000"

    func cohereSnapshot(
        revision: String? = PodcastTranscriptionModel.cohere2BQ4Revision, removeAds: Bool = true
    ) -> PodcastPreparationPolicySnapshot {
        PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cohere2BQ4,
            transcriptionPrecision: .sixteenBit, transcriptionModelRevision: revision, cloudTranscription: nil,
            removeAds: removeAds)
    }

    /// A saved Cohere snapshot that carries no revision, exactly as a stored legacy record decodes.
    func cohereSnapshotWithoutRevision(removeAds: Bool) throws -> PodcastPreparationPolicySnapshot {
        try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"cohere2BQ4","removeAds":\#(removeAds)}"#.utf8))
    }

    @Test func theAdmittedCohereRevisionIsStoredAndParakeetSnapshotsStayByteIdentical() throws {
        let current = cohereSnapshot()
        let json = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        #expect(json["transcriptionModelRevision"] as? String == PodcastTranscriptionModel.cohere2BQ4Revision)
        #expect(current.transcriptionRevisionIsCurrent)

        let stale = cohereSnapshot(revision: Self.staleRevision)
        let staleBack = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: JSONEncoder().encode(stale))
        #expect(staleBack == stale)
        #expect(staleBack.transcriptionModelRevision == Self.staleRevision)
        #expect(!staleBack.transcriptionRevisionIsCurrent)
        #expect(PodcastPreparationPipeline.policyDigest(stale) != PodcastPreparationPipeline.policyDigest(current))

        // A Cohere record with no revision cannot prove which one it ran under.
        let bare = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"cohere2BQ4","removeAds":true}"#.utf8))
        #expect(bare.transcriptionModelRevision == nil)
        #expect(!bare.transcriptionRevisionIsCurrent)

        for precision in PodcastTranscriptionPrecision.allCases {
            let parakeet = PodcastPreparationPolicySnapshot(
                transcriptPolicy: .bestAvailable, transcriptionPrecision: precision, removeAds: true)
            let keys = try #require(
                try JSONSerialization.jsonObject(with: JSONEncoder().encode(parakeet)) as? [String: Any]).keys
            #expect(!keys.contains("transcriptionModelRevision"))
            #expect(parakeet.transcriptionRevisionIsCurrent)
        }
    }

    @Test func everyWorkerCallNamesTheAdmittedRevisionForCohereAndNoneForParakeet() async throws {
        for cohere in [true, false] {
            let fixture = try await Fixture(labelled: true)
            defer { fixture.remove() }
            let worker = WorkerStub(response: Fixture.cuttingStubResponse(), writesCutAudio: Fixture.cuttingAudio)
            let policy = cohere
                ? cohereSnapshot()
                : PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
            _ = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, policy: policy)
            let requests = try await worker.allRequests().map(decodeRequest)
            #expect(requests.map { $0["adStage"] as? String } == ["transcript", "cut"])
            #expect(requests.map { $0["alignedTranscriptModelRevision"] as? String }
                == (cohere ? Array(repeating: PodcastTranscriptionModel.cohere2BQ4Revision, count: 2)
                    : [nil, nil]))
        }
    }

    @Test(arguments: [true, false])
    func aJobAdmittedUnderAnotherRevisionNeverReachesTheWorker(removeAds: Bool) async throws {
        let fixture = try await Fixture(labelled: removeAds)
        defer { fixture.remove() }
        let worker = WorkerStub(response: Fixture.cuttingStubResponse(), writesCutAudio: Fixture.cuttingAudio)
        do {
            _ = try await fixture.pipeline(worker).prepare(
                episodeID: fixture.episodeID, policy: cohereSnapshot(revision: Self.staleRevision, removeAds: removeAds))
            Issue.record("a stale admitted revision must fail the preparation")
        } catch PodcastPreparationError.workerFailed(let code, _) {
            #expect(code == "cohere-revision-changed")
        }
        #expect(try await worker.allRequests().isEmpty)
    }

    /// The admitted snapshot is validated once, before any stage policy is derived from it, so no route
    /// (labelled, ad removal off, not-sent) can resume a revision-less Cohere snapshot under today's pin.
    @Test(arguments: [true, false])
    func aCohereSnapshotWithoutARevisionNeverReachesTheWorkerOnAnyRoute(removeAds: Bool) async throws {
        let fixture = try await Fixture(labelled: removeAds)
        defer { fixture.remove() }
        let worker = WorkerStub(response: Fixture.cuttingStubResponse(), writesCutAudio: Fixture.cuttingAudio)
        let policy = try cohereSnapshotWithoutRevision(removeAds: removeAds)
        #expect(policy.transcriptionModelRevision == nil)
        // Deriving a stage policy must not substitute the pin either.
        let derived = PodcastPreparationPipeline.adRemovalOff(policy)
        #expect(derived.transcriptionModelRevision == nil)
        #expect(!derived.transcriptionRevisionIsCurrent)
        do {
            _ = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, policy: policy)
            Issue.record("a revision-less Cohere snapshot must fail the preparation")
        } catch PodcastPreparationError.workerFailed(let code, _) {
            #expect(code == "cohere-revision-changed")
        }
        #expect(try await worker.allRequests().isEmpty)
    }

    /// The cue file a deferral leaves records the model and revision the cues came from. A resumed
    /// job under a moved pin stops before the labeller; a file from another model is not reused.
    @Test func aResumedJobUnderAMovedPinStopsBeforeTheLabellerAndForeignCueFilesAreNotReused() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let clock = RetryTestClock()
        let sender = LabellerSenderStub(outcomes: [
            .fail(.temporary), .respond(LabellerResponse(text: mustCutReply(), usage: LabellerUsage())),
        ])
        try await saveFeed(in: fixture.store)
        let worker = retryWorker(try writeCueFile(to: fixture.workDirectory), fixture: fixture)
        let pipeline = retryPipeline(
            fixture, runner: worker, labelling: configureLabelling(defaults: defaults, sender: sender), clock: clock)

        // 1. A Cohere job waits for the labeller: the cue file carries its model and revision.
        var first = try await startTicket(fixture, clock: clock)
        let coherePolicy = cohereSnapshot()
        do {
            _ = try await pipeline.prepare(episodeID: fixture.episodeID, policy: coherePolicy, attempt: first)
            Issue.record("expected the labeller wait")
        } catch let waiting as PodcastPreparationError { #expect(waiting.isLabellerWaiting) }
        let file = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: cueFileURL(fixture))) as? [String: Any])
        #expect(file["transcriptionModel"] as? String == PodcastTranscriptionModel.cohere2BQ4ModelID)
        #expect(file["transcriptionModelRevision"] as? String == PodcastTranscriptionModel.cohere2BQ4Revision)
        #expect(try await stageCounts(worker) == (1, 0, 0))
        #expect(sender.requestCount == 1)

        // 2. The pin moved while it waited: the stored policy names the old revision. It stops
        // before any labeller request or worker call, and the stale cue file is gone.
        clock.advance(120)
        first = try await startTicket(fixture, clock: clock)
        do {
            _ = try await pipeline.prepare(
                episodeID: fixture.episodeID, policy: cohereSnapshot(revision: Self.staleRevision), attempt: first)
            Issue.record("expected the moved pin to stop the resumed job")
        } catch PodcastPreparationError.workerFailed(let code, _) { #expect(code == "cohere-revision-changed") }
        #expect(sender.requestCount == 1, "no cues were sent to the labeller")
        #expect(try await stageCounts(worker) == (1, 0, 0), "no cut was requested")
        #expect(!FileManager.default.fileExists(atPath: cueFileURL(fixture).path))
    }

    @Test func aCueFileFromAnotherModelOrRevisionIsNotReusedByACohereJob() async throws {
        for foreign in ["parakeet", "oldRevision"] {
            let fixture = try await Fixture()
            let (defaults, defaultsName) = makeDefaults()
            defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
            let clock = RetryTestClock()
            let sender = LabellerSenderStub(outcomes: [
                .fail(.temporary), .respond(LabellerResponse(text: mustCutReply(), usage: LabellerUsage())),
            ])
            try await saveFeed(in: fixture.store)
            let worker = retryWorker(try writeCueFile(to: fixture.workDirectory), fixture: fixture)
            let pipeline = retryPipeline(
                fixture, runner: worker, labelling: configureLabelling(defaults: defaults, sender: sender),
                clock: clock)
            // The first run's policy decides what the cue file records.
            let firstPolicy = foreign == "parakeet"
                ? PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
                : cohereSnapshot()
            do {
                _ = try await pipeline.prepare(
                    episodeID: fixture.episodeID, policy: firstPolicy,
                    attempt: try await startTicket(fixture, clock: clock))
            } catch let waiting as PodcastPreparationError { #expect(waiting.isLabellerWaiting) }
            if foreign == "oldRevision" {
                var file = try #require(
                    try JSONSerialization.jsonObject(with: Data(contentsOf: cueFileURL(fixture))) as? [String: Any])
                file["transcriptionModelRevision"] = Self.staleRevision
                try JSONSerialization.data(withJSONObject: file).write(to: cueFileURL(fixture))
            }
            clock.advance(120)
            _ = try await pipeline.prepare(
                episodeID: fixture.episodeID, policy: cohereSnapshot(),
                attempt: try await startTicket(fixture, clock: clock))
            #expect(try await stageCounts(worker) == (2, 1, 0), "\(foreign): the transcript runs again under Cohere")
        }
    }
}
