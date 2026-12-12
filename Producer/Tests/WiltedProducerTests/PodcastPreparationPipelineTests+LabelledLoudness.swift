import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// The labelled path's opt-in voice leveling. A no-ads result whose only
/// change is the measured render is accepted on a whole-identity timeline,
/// exactly when the request asked for it, and a fallback that must keep the
/// original never asks the worker to level.
extension PodcastPreparationPipelineTests {

    private static func levelledKeep(_ start: Double, _ end: Double, at output: Double) -> [String: Any] {
        ["startSeconds": start, "endSeconds": end, "outputStartSeconds": output]
    }

    /// A function, not a stored property: `[String: Any]` is not `Sendable`.
    private static func levelledLoudness() -> [String: Any] {
        ["inputIntegratedLufs": -19.0, "inputTruePeakDbtp": -4.0,
         "outputIntegratedLufs": -16.2, "outputTruePeakDbtp": -2.0,
         "targetIntegratedLufs": -16.0, "truePeakCeilingDbtp": -1.5]
    }

    /// The worker's no-ads answer when the leveling render is the only change:
    /// no advertisement, no pause trimmed, one whole-identity keep map, and
    /// the render's own measurements.
    private static func levelledNoAdsResponse(duration: Double = 12.0) -> [String: Any] {
        [
            "ok": true, "protocolVersion": 2, "timing": "aligned", "audioPath": "leveled.mp3",
            "audioChanged": true, "durationSeconds": duration, "removedSeconds": 0.0,
            "text": "Quiet guest. Loud host.",
            "cues": [["startSeconds": 1.25, "endSeconds": 2.5, "text": "Quiet guest."],
                     ["startSeconds": 5.0, "endSeconds": 6.5, "text": "Loud host."]],
            "adSegments": [[String: Any]](),
            "keepIntervals": [levelledKeep(0, 12, at: 0)],
            "audioLoudness": levelledLoudness(),
            "report": ["outcome": "noAds", "rawNominations": [[String: Any]](),
                       "audit": WorkerStub.labelledAudit()],
        ]
    }

    private static func decodeLevelled(
        _ response: [String: Any], evenOutVoiceLoudness: Bool = true
    ) throws -> PodcastPreparationPipeline.WorkerPayload {
        try PodcastPreparationPipeline.decode(
            JSONSerialization.data(withJSONObject: response),
            evenOutVoiceLoudness: evenOutVoiceLoudness)
    }

    // MARK: The decoded contract

    @Test func acceptsAMeasuredLevelledNoAdsResultOnAWholeIdentityTimeline() throws {
        let payload = try Self.decodeLevelled(Self.levelledNoAdsResponse())
        #expect(payload.adRemovalOutcome == "noAds")
        #expect(payload.audioChanged)
        #expect(payload.adSegments.isEmpty && payload.removedSeconds == 0)
        #expect(payload.silenceTrims.isEmpty)
        #expect(payload.keepIntervals.map { $0.startSeconds..<$0.endSeconds } == [0..<12])
        #expect(payload.keepIntervals.map { $0.outputStartSeconds } == [0])
        #expect(payload.timeline.removed.isEmpty && payload.timeline.kept.count == 1)
        #expect(payload.audioLoudness?["outputIntegratedLufs"] == -16.2)
        #expect(payload.audioLoudnessSkippedReason == nil)
        #expect(payload.adsMayRemain == false)
        // Cues ride the identity timeline unchanged.
        #expect(payload.cues.map(\.startSeconds) == [1.25, 5.0])
        #expect(payload.cues.map(\.endSeconds) == [2.5, 6.5])
        #expect(payload.cues.map(\.text) == ["Quiet guest.", "Loud host."])
        // The leveling render's own duration tolerance, as the worker enforces it.
        let withinTolerance = try Self.decodeLevelled(Self.levelledNoAdsResponse(duration: 12.05))
        #expect(withinTolerance.keepIntervals.map { $0.endSeconds } == [12.0])
    }

    @Test func refusesLevelledNoAdsResultsThatDoNotCarryTheirEvidence() throws {
        let inconsistent = PodcastPreparationError.malformedWorkerResponse("inconsistent ad-removal report")
        var noMetrics = Self.levelledNoAdsResponse()
        noMetrics["audioLoudness"] = nil
        var skipped = Self.levelledNoAdsResponse()
        skipped["audioLoudness"] = nil
        skipped["audioLoudnessSkippedReason"] = "loudness-input-invalid"
        var conflictingMetrics = skipped
        conflictingMetrics["audioLoudness"] = Self.levelledLoudness()
        var gap = Self.levelledNoAdsResponse()
        gap["keepIntervals"] = [Self.levelledKeep(0, 6, at: 0), Self.levelledKeep(6.5, 12, at: 6)]
        var lateStart = Self.levelledNoAdsResponse()
        lateStart["keepIntervals"] = [Self.levelledKeep(0.5, 12, at: 0)]
        var shortEnd = Self.levelledNoAdsResponse()
        shortEnd["keepIntervals"] = [Self.levelledKeep(0, 11, at: 0)]
        var durationDrift = Self.levelledNoAdsResponse()
        durationDrift["durationSeconds"] = 12.06
        var removed = Self.levelledNoAdsResponse()
        removed["removedSeconds"] = 2.0
        var trim = Self.levelledNoAdsResponse()
        trim["silenceTrims"] = [["startSeconds": 11.0, "endSeconds": 12.0]]
        let ad: [String: Any] = ["startSeconds": 3.0, "endSeconds": 7.5, "label": "host read", "confidence": 0.91]
        var withAd = Self.levelledNoAdsResponse()
        withAd["adSegments"] = [ad]
        withAd["report"] = ["outcome": "noAds", "rawNominations": [ad],
                            "audit": WorkerStub.labelledAudit(proposed: 1, cut: 1)]
        let cases: [(String, [String: Any])] = [
            ("no loudness measurements", noMetrics),
            ("a skipped loudness render", skipped),
            ("a claimed measurement alongside a skip", conflictingMetrics),
            ("a gap in the keep map", gap),
            ("a keep map that starts late", lateStart),
            ("a keep map that ends early", shortEnd),
            ("a duration beyond the render tolerance", durationDrift),
            ("removed seconds beside the identity map", removed),
            ("trimmed pauses beside the identity map", trim),
        ]
        for (name, response) in cases {
            #expect(throws: inconsistent, "\(name)") { _ = try Self.decodeLevelled(response) }
        }
        #expect(throws: inconsistent, "a request that did not opt in") {
            _ = try Self.decodeLevelled(Self.levelledNoAdsResponse(), evenOutVoiceLoudness: false)
        }
        #expect(throws: PodcastPreparationError.malformedWorkerResponse("invalid preparation timeline")) {
            _ = try Self.decodeLevelled(withAd)
        }
        var shifted = Self.levelledNoAdsResponse()
        shifted["keepIntervals"] = [Self.levelledKeep(0, 6, at: 0), Self.levelledKeep(6, 12, at: 5)]
        #expect(throws: PodcastPreparationError.malformedWorkerResponse("invalid preparation timeline")) {
            _ = try Self.decodeLevelled(shifted)
        }
    }

    // MARK: The labelled run

    /// The scenario end to end: a labelled cut stage with no breaks, on a show
    /// opted into leveling, delivers changed audio that is only the render --
    /// and the episode keeps its timeline, its cues and the listener's place.
    @Test func labelledNoAdsLevelledEpisodeKeepsItsTimelineCuesAndPlace() async throws {
        let fixture = try await Fixture(labelled: true)
        defer { fixture.remove() }
        try await fixture.store.save(playback: try PlaybackState(
            itemID: fixture.episodeID, revisionID: fixture.revisionID, sessionID: "listen-1",
            sequence: 3, positionSeconds: 5.25, durationSeconds: 12, completed: false,
            intent: .progress, deviceID: "mac-1",
            updatedAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_150))))
        let leveled = Data("leveled-audio-bytes".utf8)
        let worker = WorkerStub(response: Self.levelledNoAdsResponse(), writesCutAudio: leveled)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: true, evenOutVoiceLoudness: true)
        let result = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, policy: policy)

        let requests = await worker.allRequests()
        #expect(requests.count == 2, "one transcript stage and one cut stage, nothing more")
        let cutData = try #require(requests.last)
        let cut = try #require(try JSONSerialization.jsonObject(with: cutData) as? [String: Any])
        #expect(cut["adStage"] as? String == "cut")
        #expect(cut["evenOutVoiceLoudness"] as? Bool == true)
        #expect(fixture.sender?.requestCount == 1)

        #expect(result.adRemovalOutcome == "noAds")
        #expect(result.removedSeconds == 0 && result.adSegments.isEmpty)
        #expect(result.revision.revisionID != fixture.revisionID)
        #expect(try Data(contentsOf: result.mediaURL) == leveled)
        #expect(result.transcript.cues?.map(\.startSeconds) == [1.25, 5.0])
        #expect(result.transcript.cues?.map(\.endSeconds) == [2.5, 6.5])
        #expect(result.transcript.cues?.map(\.text) == ["Quiet guest.", "Loud host."])
        let carried = try #require(try await fixture.store.playbackState(
            for: fixture.episodeID, revisionID: result.revision.revisionID))
        #expect(carried.positionSeconds == 5.25, "an identity keep map carries the place unchanged")
        #expect(carried.durationSeconds == 12.0)

        let entries = try await fixture.store.preparationJournal(
            for: PodcastPreparationPipeline.requestID(for: fixture.episodeID))
        let evidence = try #require(entries.first { $0.id.contains("|pipeline.result#") }?.status.evidence)
        #expect(evidence.fields["adRemovalOutcome"] == "noAds")
        #expect(evidence.fields["audioChanged"] == "true")
        #expect(evidence.fields["loudness.outputIntegratedLufs"] == "-16.20")
        #expect(evidence.fields["silenceRemovedSeconds"] == nil)
        let terminal = try #require(entries.last { $0.status.terminal })
        #expect(terminal.status.timeline?.removed.isEmpty == true)
        #expect(terminal.status.timeline?.kept.count == 1)
    }

    // MARK: The fallback that must keep the original

    private static func keptOriginalResponse(audioPath: String) -> [String: Any] {
        [
            "ok": true, "timing": "aligned", "audioPath": audioPath, "audioChanged": false,
            "durationSeconds": 12, "text": "Kept.", "cues": [[String: Any]](),
            "removedSeconds": 0, "adSegments": [[String: Any]](), "keepIntervals": [[String: Any]](),
            "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()],
        ]
    }

    /// A labelled failure that keeps the whole original asks its fallback
    /// worker call for no leveling render, publishes the unchanged source,
    /// and reports the warning truthfully.
    @Test func uncertainFallbackSkipsLevelingAndKeepsTheOriginal() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        let sender = LabellerSenderStub(outcomes: [.fail(.keyRejected)])
        defer {
            fixture.remove()
            defaults.removePersistentDomain(forName: defaultsName)
        }
        try await saveFeed(in: fixture.store)
        let cue = try writeCueFile(to: fixture.workDirectory)
        let originalPath = fixture.audioURL.path
        let worker = LabelledStageWorker { request, _ in
            if request["adStage"] as? String == "transcript" {
                return ([
                    "ok": true, "adStage": "transcript", "timing": "aligned",
                    "durationSeconds": 12, "labellerCuesPath": cue.path, "labellerCuesDigest": cue.digest,
                ], nil)
            }
            #expect(request["adStage"] == nil)
            #expect(request["removeAds"] as? Bool == false)
            #expect(request["evenOutVoiceLoudness"] == nil,
                    "a fallback that must keep the original asks for no leveling")
            return (Self.keptOriginalResponse(audioPath: originalPath), nil)
        }
        let labelling = configureLabelling(defaults: defaults, sender: sender)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: true, evenOutVoiceLoudness: true)
        let result = try await labelledPipeline(fixture, runner: worker, labelling: labelling)
            .prepare(episodeID: fixture.episodeID, policy: policy)
        let requests = await worker.allRequests()
        #expect(requests.count == 2, "one transcript stage and one fallback call, nothing more")
        #expect(sender.requestCount == 1)
        #expect(result.adRemovalOutcome == "uncertain")
        #expect(result.warning == "Some ads may remain: Provider key was rejected. Update it in Settings.")
        #expect(result.revision.revisionID == fixture.revisionID)
        #expect(try Data(contentsOf: result.mediaURL) == Fixture.originalBody)
    }

    /// A not-sent stop carries a warning too, so its single worker call also
    /// asks for no leveling and the original is published as it is.
    @Test func notSentFallbackSkipsLevelingAndKeepsTheOriginal() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        let sender = LabellerSenderStub(outcomes: [
            .respond(LabellerResponse(text: mustCutReply(), usage: LabellerUsage()))
        ])
        defer {
            fixture.remove()
            defaults.removePersistentDomain(forName: defaultsName)
        }
        try await saveFeed(in: fixture.store)
        let originalPath = fixture.audioURL.path
        let worker = LabelledStageWorker { request, _ in
            #expect(request["adStage"] == nil)
            #expect(request["removeAds"] as? Bool == false)
            #expect(request["evenOutVoiceLoudness"] == nil,
                    "a fallback that must keep the original asks for no leveling")
            return (Self.keptOriginalResponse(audioPath: originalPath), nil)
        }
        let labelling = configureLabelling(defaults: defaults, sender: sender, enabled: false)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: true, evenOutVoiceLoudness: true)
        let result = try await labelledPipeline(fixture, runner: worker, labelling: labelling)
            .prepare(episodeID: fixture.episodeID, policy: policy)
        let requests = await worker.allRequests()
        #expect(requests.count == 1)
        #expect(sender.requestCount == 0, "nothing is sent to the provider")
        #expect(result.adRemovalOutcome == "disabled")
        #expect(result.warning == "Online ad finding is off.")
        #expect(result.revision.revisionID == fixture.revisionID)
        #expect(try Data(contentsOf: result.mediaURL) == Fixture.originalBody)
    }

    /// The intentional off route carries no warning, so it still levels: an
    /// ad-free show keeps its leveling choice, and its changed disabled
    /// result is accepted exactly as before.
    @Test func offRouteWithoutWarningStillRequestsLeveling() async throws {
        let fixture = try await Fixture(labelled: true)
        defer { fixture.remove() }
        let leveled = Data("off-route-leveled-audio".utf8)
        let response: [String: Any] = [
            "ok": true, "timing": "aligned", "audioChanged": true, "durationSeconds": 12.0,
            "text": "Quiet guest. Loud host.",
            "cues": [["startSeconds": 1.25, "endSeconds": 2.5, "text": "Quiet guest."],
                     ["startSeconds": 5.0, "endSeconds": 6.5, "text": "Loud host."]],
            "removedSeconds": 0.0, "adSegments": [[String: Any]](),
            "keepIntervals": [Self.levelledKeep(0, 12, at: 0)],
            "audioLoudness": Self.levelledLoudness(),
        ]
        let worker = WorkerStub(response: response, writesCutAudio: leveled)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, removeAds: false, evenOutVoiceLoudness: true)
        let result = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, policy: policy)
        let lastRequest = try #require(await worker.lastRequest())
        let request = try #require(try JSONSerialization.jsonObject(with: lastRequest) as? [String: Any])
        #expect(request["adStage"] == nil)
        #expect(request["removeAds"] as? Bool == false)
        #expect(request["evenOutVoiceLoudness"] as? Bool == true)
        #expect(result.adRemovalOutcome == "disabled")
        #expect(result.warning == nil)
        #expect(result.revision.revisionID != fixture.revisionID)
        #expect(try Data(contentsOf: result.mediaURL) == leveled)
    }
}
