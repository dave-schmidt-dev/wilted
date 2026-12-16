import CryptoKit
import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// Scripted provider for the correction pass: answers the ad-label request
/// with one must-cut break and each correction request from a script, and
/// tells the two kinds of request apart by their prompt prefix.
final class CorrectionScriptSender: LabellerSending, @unchecked Sendable {
    enum Script: Sendable {
        case reply(String)
        case fail
    }

    private let lock = NSLock()
    private var script: [Script]
    private var labelRequests = 0
    private var correctionRequests: [LabellerRequest] = []
    private var countedStarts = 0
    private var released: Bool
    private let failsLabel: Bool

    /// With `gated`, correction requests wait until `release()` is called (the
    /// cut worker does that), so a run only finishes corrected if they were
    /// started before the cut and awaited after it.
    init(correctionScript: [Script], gated: Bool = false, failsLabel: Bool = false) {
        self.failsLabel = failsLabel
        script = correctionScript
        released = !gated
    }

    func release() { lock.withLock { released = true } }

    var labelRequestCount: Int { lock.withLock { labelRequests } }
    var correctionCount: Int { lock.withLock { correctionRequests.count } }
    var correctionModels: [(String, String)] {
        lock.withLock { correctionRequests.map { ($0.modelID, $0.reasoningLevel) } }
    }
    /// How many times a request told its caller it had started.
    var startedCount: Int { lock.withLock { countedStarts } }

    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse {
        onRequestStarted()
        if request.prompt.hasPrefix(TranscriptCorrection.instruction) {
            var waited = 0
            while !lock.withLock({ released }) && waited < 300 {
                try await Task.sleep(nanoseconds: 10_000_000)
                waited += 1
            }
            guard lock.withLock({ released }) else { throw LabellerFailure.temporary }
        }
        let next: Script? = lock.withLock {
            countedStarts += 1
            if request.prompt.hasPrefix(TranscriptCorrection.instruction) {
                correctionRequests.append(request)
                return script.isEmpty ? .fail : script.removeFirst()
            }
            labelRequests += 1
            return nil
        }
        guard let next else {
            if failsLabel { throw LabellerFailure.temporary }
            let reply = #"{"breaks":[{"startSegment":1,"endSegment":2,"kind":"sponsor","label":"must-cut","advertisers":["Fizzbolt"]}]}"#
            return LabellerResponse(text: reply, usage: LabellerUsage())
        }
        switch next {
        case .reply(let text): return LabellerResponse(text: text, usage: LabellerUsage())
        case .fail: throw LabellerFailure.temporary
        }
    }
}

extension PodcastPreparationPipelineTests {
    struct CorrectionRun {
        let cueTexts: [String]
        let text: String?
        let digest: String
        let sender: CorrectionScriptSender
        let requestCount: Int
        let stages: [String]
        let outcome: String
    }

    static let agreedFix = #"{"replace":[{"from":"Fizzbolt","to":"Fizbolt","rule":"c","why":"invented"}]}"#

    /// Runs one labelled episode whose cut keeps a cue naming "Fizzbolt".
    private func correctionPipeline(
        _ fixture: Fixture,
        runner: some PodcastPipelineRunning,
        labelling: PodcastLabellingServices,
        preferences: TranscriptCorrectionPreferences,
        sender: any LabellerSending
    ) -> PodcastPreparationPipeline {
        PodcastPreparationPipeline(
            store: fixture.store, workDirectory: fixture.workDirectory, runner: runner,
            now: { Date(timeIntervalSince1970: 1_700_000_200) }, appVersion: nil,
            labelling: labelling, transcriptCorrectionPreferences: preferences,
            transcriptCorrectionSenderFactory: { _ in sender })
    }

    func runCorrection(
        provider: AdLabellerProvider, script: [CorrectionScriptSender.Script], gated: Bool = false,
        adProvider: AdLabellerProvider? = nil,
        retainedText: String? = nil,
        retainOnlyLastCue: Bool = false,
        correction: (TranscriptCorrectionPreferences) -> Void = { _ in }
    ) async throws -> CorrectionRun {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer {
            fixture.remove()
            defaults.removePersistentDomain(forName: defaultsName)
        }
        let sender = CorrectionScriptSender(correctionScript: script, gated: gated)
        let preferences = AdLabellerPreferences(preferences: defaults)
        preferences.isEnabled = true
        preferences.provider = adProvider ?? provider
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: defaults)
        correctionPreferences.destination = .provider(provider)
        correctionPreferences.isEnabled = true
        correction(correctionPreferences)
        preferences.setConfirmed(feedID: Self.labelledFeedID.rawValue, true)
        let counter = LabellerRequestCounter(preferences: defaults)
        let labelling = PodcastLabellingServices(
            preferences: preferences, counter: counter,
            keyStore: InMemoryLabellerKeyStore(key: Self.labelledKey), sender: sender)
        try await saveFeed(in: fixture.store)
        let cue = try writeCueFile(to: fixture.workDirectory)
        let worker = LabelledStageWorker { request, _ in
            if request["adStage"] as? String == "transcript" {
                return ([
                    "ok": true, "adStage": "transcript", "timing": "aligned",
                    "durationSeconds": 12, "labellerCuesPath": cue.path, "labellerCuesDigest": cue.digest,
                ], nil)
            }
            sender.release()
            var response = Self.cutResponse(audioPath: request["outputPath"] as? String ?? "")
            response["text"] = retainedText ?? "Fizzbolt makes widgets. Fizzbolt again."
            response["cues"] = retainOnlyLastCue
                ? [["startSeconds": 1.5, "endSeconds": 3.0, "text": "Fizzbolt again."]]
                : [
                    ["startSeconds": 0.0, "endSeconds": 1.5, "text": "Fizzbolt makes widgets."],
                    ["startSeconds": 1.5, "endSeconds": 3.0, "text": "Fizzbolt again."],
                ]
            return (response, Fixture.cuttingAudio)
        }
        let status = StatusLog()
        let result = try await correctionPipeline(
            fixture, runner: worker, labelling: labelling,
            preferences: correctionPreferences, sender: sender)
            .prepare(episodeID: fixture.episodeID, onStatus: { status.append($0.stage, detail: $0.detail) })
        let stored = try #require(try await fixture.store.preparationOutcome(
            for: fixture.episodeID, revisionID: result.revision.revisionID))
        return CorrectionRun(
            cueTexts: (result.transcript.cues ?? []).map(\.text), text: result.transcript.text,
            digest: stored.policyDigest, sender: sender, requestCount: counter.count,
            stages: status.stages, outcome: result.adRemovalOutcome)
    }

    private struct LocalRun {
        let cues: [String]
        let text: String?
        let stages: [String]
        let correctionRequests: Int
    }

    private func runLocalCorrection(modelPresent: Bool) async throws -> LocalRun {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer {
            fixture.remove()
            defaults.removePersistentDomain(forName: defaultsName)
        }
        try await saveFeed(in: fixture.store)
        let modelDirectory = fixture.workDirectory.appendingPathComponent(
            LocalTranscriptCorrection.expectedModelDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        let modelURL = modelDirectory.appendingPathComponent(LocalTranscriptCorrection.expectedModelFilename)
        if modelPresent { try Data("synthetic model bytes; no inference".utf8).write(to: modelURL) }

        let preferences = TranscriptCorrectionPreferences(preferences: defaults)
        preferences.destination = .local
        preferences.isEnabled = true
        let worker = LabelledStageWorker { request, _ in
            if request["operation"] as? String == "correctTranscript" {
                let data = try Self.localCorrectionReply(request: request, modelURL: modelURL)
                return (try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]), nil)
            }
            return ([
                "ok": true, "timing": "aligned", "audioPath": fixture.audioURL.path,
                "audioChanged": false, "durationSeconds": 12, "text": "Fizzbolt makes widgets.",
                "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()],
                "cues": [["startSeconds": 0.0, "endSeconds": 12.0, "text": "Fizzbolt makes widgets."]],
                "removedSeconds": 0, "adSegments": [[String: Any]](), "keepIntervals": [[String: Any]](),
            ], nil)
        }
        let status = StatusLog()
        let pipeline = PodcastPreparationPipeline(
            store: fixture.store, workDirectory: fixture.workDirectory, runner: worker,
            now: { Date(timeIntervalSince1970: 1_700_000_200) }, appVersion: nil,
            labelling: nil, transcriptCorrectionPreferences: preferences,
            transcriptCorrectionLocalConfiguration: .init(modelURL: modelURL))
        let result = try await pipeline.prepare(
            episodeID: fixture.episodeID,
            policy: PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: false),
            onStatus: { status.append($0.stage, detail: $0.detail) })
        let requests = try await worker.allRequests().map { try decodeRequest($0) }
        return LocalRun(
            cues: (result.transcript.cues ?? []).map(\.text), text: result.transcript.text,
            stages: status.stages,
            correctionRequests: requests.filter { $0["operation"] as? String == "correctTranscript" }.count)
    }

    private static func localCorrectionReply(request: [String: Any], modelURL: URL) throws -> Data {
        guard let instruction = request["instruction"] as? String,
              let title = request["episodeTitle"] as? String,
              let cueTexts = request["cues"] as? [String],
              let requestID = request["requestID"] as? String,
              let version = request["protocolVersion"] as? Int,
              let operation = request["operation"] as? String else {
            throw PodcastPreparationError.malformedWorkerResponse("local correction request was incomplete")
        }
        let modelDigest = SHA256.hash(data: try Data(contentsOf: modelURL))
            .map { String(format: "%02x", $0) }.joined()
        let replacement: [String: String] = [
            "from": "Fizzbolt", "to": "Fizbolt", "rule": "c", "why": "synthetic fixture"
        ]
        return try JSONSerialization.data(withJSONObject: [
            "ok": true, "protocolVersion": version, "operation": operation, "requestID": requestID,
            "inputDigest": LocalTranscriptCorrection.inputDigest(
                instruction: instruction, episodeTitle: title,
                showNotes: request["showNotes"] as? String, cues: cueTexts),
            "modelIdentity": modelDigest, "coverage": "whole", "inputCueCount": cueTexts.count,
            "seeds": [11, 29], "passCueRanges": [[[0, cueTexts.count]], [[0, cueTexts.count]]],
            "completionTokens": [14, 12], "replies": [[replacement], [replacement]],
        ] as [String: Any])
    }

    @Test func localCorrectionWorksWithNoAdServicesAndKeepsPublicationWhenModelIsAbsent() async throws {
        let success = try await runLocalCorrection(modelPresent: true)
        #expect(success.text == "Fizbolt makes widgets.")
        #expect(success.cues == ["Fizbolt makes widgets."])
        #expect(success.correctionRequests == 1)
        #expect(success.stages.contains("transcript.correct.complete"))

        let missing = try await runLocalCorrection(modelPresent: false)
        #expect(missing.text == "Fizzbolt makes widgets.")
        #expect(missing.cues == ["Fizzbolt makes widgets."])
        #expect(missing.correctionRequests == 0)
        #expect(missing.stages.contains("transcript.correct.skipped"))
    }

    enum Route { case adsOff, adFree, labelFails }

    /// Runs one episode whose worker returns a transcript naming "Fizzbolt" on a route
    /// that never reaches the online cut: ad removal off, an ad-free feed, or a labelled
    /// attempt that fails and falls back to the whole original.
    func runUncutCorrection(
        provider: AdLabellerProvider, script: [CorrectionScriptSender.Script], route: Route = .adsOff,
        adProvider: AdLabellerProvider? = nil,
        correction: (TranscriptCorrectionPreferences) -> Void = { _ in }
    ) async throws -> CorrectionRun {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer {
            fixture.remove()
            defaults.removePersistentDomain(forName: defaultsName)
        }
        let sender = CorrectionScriptSender(correctionScript: script, failsLabel: route == .labelFails)
        let preferences = AdLabellerPreferences(preferences: defaults)
        preferences.isEnabled = true
        preferences.provider = adProvider ?? provider
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: defaults)
        correctionPreferences.destination = .provider(provider)
        correctionPreferences.isEnabled = true
        correction(correctionPreferences)
        preferences.setConfirmed(feedID: Self.labelledFeedID.rawValue, true)
        if route == .adFree { defaults.set([Self.labelledFeedID.rawValue], forKey: AdLabellerPreferences.adFreeFeedsKey) }
        let counter = LabellerRequestCounter(preferences: defaults)
        let labelling = PodcastLabellingServices(
            preferences: preferences, counter: counter,
            keyStore: InMemoryLabellerKeyStore(key: Self.labelledKey), sender: sender)
        try await saveFeed(in: fixture.store)
        let cue = try writeCueFile(to: fixture.workDirectory)
        let worker = LabelledStageWorker { request, _ in
            if request["adStage"] as? String == "transcript" {
                return ([
                    "ok": true, "adStage": "transcript", "timing": "aligned",
                    "durationSeconds": 12, "labellerCuesPath": cue.path, "labellerCuesDigest": cue.digest,
                ], nil)
            }
            return ([
                "ok": true, "timing": "aligned", "audioPath": fixture.audioURL.path, "audioChanged": false,
                "durationSeconds": 12, "text": "Fizzbolt makes widgets. Fizzbolt again.",
                "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()],
                "cues": [
                    ["startSeconds": 0.0, "endSeconds": 1.5, "text": "Fizzbolt makes widgets."],
                    ["startSeconds": 1.5, "endSeconds": 3.0, "text": "Fizzbolt again."],
                ],
            ], nil)
        }
        let status = StatusLog()
        let result = try await correctionPipeline(
            fixture, runner: worker, labelling: labelling,
            preferences: correctionPreferences, sender: sender).prepare(
            episodeID: fixture.episodeID,
            policy: PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: route == .labelFails),
            onStatus: { status.append($0.stage, detail: $0.detail) })
        let stored = try #require(try await fixture.store.preparationOutcome(
            for: fixture.episodeID, revisionID: result.revision.revisionID))
        let saved = try #require(try await fixture.store.transcripts(
            for: [fixture.episodeID: result.revision.revisionID])[fixture.episodeID])
        return CorrectionRun(
            cueTexts: (saved.cues ?? []).map(\.text), text: saved.text,
            digest: stored.policyDigest, sender: sender, requestCount: counter.count,
            stages: status.stages, outcome: result.adRemovalOutcome)
    }

    @Test func transcriptCorrectionRunsWhenAdRemovalIsOffOrTheFeedIsAdFree() async throws {
        for route in [Route.adsOff, .adFree] {
            let run = try await runUncutCorrection(
                provider: .opencodeGoKey, script: [.reply(Self.agreedFix), .reply(Self.agreedFix)], route: route)
            #expect(run.cueTexts == ["Fizbolt makes widgets.", "Fizbolt again."])
            #expect(run.text == "Fizbolt makes widgets. Fizbolt again.")
            #expect(run.stages.contains("transcript.correct.wait"))
            #expect(run.stages.contains("transcript.correct.complete"))
            #expect(run.sender.correctionCount == 2)
            #expect(run.sender.labelRequestCount == 0)
            #expect(run.requestCount == 0)
        }
    }

    @Test func aLabelledAttemptThatFallsBackToTheWholeOriginalIsCorrectedOnce() async throws {
        let run = try await runUncutCorrection(
            provider: .openCodeCLI, script: Array(repeating: .reply(Self.agreedFix), count: 2), route: .labelFails)
        #expect(run.cueTexts.contains("Fizbolt makes widgets."))
        #expect(run.sender.labelRequestCount == 1)
        #expect(run.sender.correctionCount == 2)
        #expect(run.stages.filter { $0 == "transcript.correct.complete" }.count == 1)
    }

    @Test func aFailedCorrectionOnAnUncutRouteLeavesTheCommitUncorrectedAndTheOutcomeUnchanged() async throws {
        let corrected = try await runUncutCorrection(
            provider: .opencodeGoKey, script: [.reply(Self.agreedFix), .reply(Self.agreedFix)])
        let failed = try await runUncutCorrection(provider: .opencodeGoKey, script: [.fail, .reply(Self.agreedFix)])
        #expect(failed.cueTexts == ["Fizzbolt makes widgets.", "Fizzbolt again."])
        #expect(failed.text == "Fizzbolt makes widgets. Fizzbolt again.")
        #expect(failed.outcome == corrected.outcome)
        #expect(failed.digest == corrected.digest)
        #expect(failed.stages.contains("transcript.correct.skipped"))
        let disagreeing = try await runUncutCorrection(
            provider: .opencodeGoKey, script: [.reply(Self.agreedFix), .reply(#"{"replace":[]}"#)])
        #expect(disagreeing.cueTexts == failed.cueTexts)
    }

    @Test func aProviderThatIsNotOpenCodeIsCorrectedWithItsResolvedModelOnEveryRoute() async throws {
        let model = try #require(AdLabellerModelCatalog.modelsByProvider[.anthropicKey]?.first?.id)
        let both: [CorrectionScriptSender.Script] = [.reply(Self.agreedFix), .reply(Self.agreedFix)]
        for route in [Route.adsOff, .adFree] {
            let run = try await runUncutCorrection(provider: .anthropicKey, script: both, route: route)
            #expect(run.cueTexts == ["Fizbolt makes widgets.", "Fizbolt again."])
            #expect(run.sender.correctionModels.allSatisfy { $0 == (model, "low") })
        }
        let labelled = try await runCorrection(provider: .anthropicKey, script: both)
        #expect(labelled.cueTexts == ["Fizbolt makes widgets.", "Fizbolt again."])
        #expect(labelled.sender.correctionModels.allSatisfy { $0 == (model, "low") })
    }

    @Test func savedPerProviderValuesWinAndAnInvalidSavedModelFailsClosed() async throws {
        let both: [CorrectionScriptSender.Script] = [.reply(Self.agreedFix), .reply(Self.agreedFix)]
        let saved = try await runUncutCorrection(provider: .opencodeGoKey, script: both) {
            $0.setModelID("deepseek-v4-pro", for: .opencodeGoKey)
            $0.setLevel("high", for: .opencodeGoKey)
        }
        #expect(saved.sender.correctionModels.allSatisfy { $0 == ("deepseek-v4-pro", "high") })
        let invalid = try await runUncutCorrection(provider: .opencodeGoKey, script: both) {
            $0.setModelID("not-a-model", for: .opencodeGoKey)
            $0.setLevel("high", for: .opencodeGoKey)
        }
        #expect(invalid.sender.correctionCount == 0)
        #expect(invalid.cueTexts == ["Fizzbolt makes widgets.", "Fizzbolt again."])
        #expect(invalid.stages.contains("transcript.correct.skipped"))
    }

    @Test func switchedOffSendsNoCorrectionRequestOnAnyRoute() async throws {
        let both: [CorrectionScriptSender.Script] = [.reply(Self.agreedFix), .reply(Self.agreedFix)]
        for route in [Route.adsOff, .adFree, .labelFails] {
            let run = try await runUncutCorrection(provider: .opencodeGoKey, script: both, route: route) {
                $0.isEnabled = false
            }
            #expect(run.sender.correctionCount == 0)
            #expect(run.cueTexts == ["Fizzbolt makes widgets.", "Fizzbolt again."])
            #expect(!run.stages.contains { $0.hasPrefix("transcript.correct") })
        }
        let labelled = try await runCorrection(provider: .opencodeGoKey, script: both) { $0.isEnabled = false }
        #expect(labelled.sender.correctionCount == 0)
        #expect(labelled.sender.labelRequestCount == 1)
        #expect(!labelled.stages.contains { $0.hasPrefix("transcript.correct") })
    }


    @Test func correctionStaysBoundToItsProviderWhenTheAdProviderDiffers() async throws {
        let model = try #require(AdLabellerModelCatalog.modelsByProvider[.anthropicKey]?.first?.id)
        let run = try await runCorrection(
            provider: .anthropicKey,
            script: [.reply(Self.agreedFix), .reply(Self.agreedFix)],
            adProvider: .opencodeGoKey)
        #expect(run.sender.correctionModels.allSatisfy { $0 == (model, "low") })
        #expect(run.sender.labelRequestCount == 1)
        #expect(run.sender.correctionCount == 2)
    }

    @Test func aSuccessfulCutAppliesRepliesToTheCuesItActuallyRetained() async throws {
        let run = try await runCorrection(
            provider: .opencodeGoKey,
            script: [.reply(Self.agreedFix), .reply(Self.agreedFix)],
            retainedText: "Fizzbolt again.", retainOnlyLastCue: true)
        #expect(run.cueTexts == ["Fizbolt again."])
        #expect(run.text == "Fizbolt again.")
        #expect(run.sender.correctionCount == 2)
    }

    @Test func transcriptCorrectionBothRepliesAgreeCorrectsPublishedCues() async throws {
        let run = try await runCorrection(
            provider: .opencodeGoKey, script: [.reply(Self.agreedFix), .reply(Self.agreedFix)])
        #expect(run.cueTexts == ["Fizbolt makes widgets.", "Fizbolt again."])
        #expect(run.text == "Fizbolt makes widgets. Fizbolt again.")
        #expect(run.stages.contains("transcript.correct.complete"))
        #expect(run.sender.correctionCount == 2)
        #expect(run.sender.correctionModels.allSatisfy { $0 == ("deepseek-v4.1-flash", "low") })
    }

    @Test func transcriptCorrectionRequestsOverlapTheCutAndAreAwaitedAfterIt() async throws {
        let run = try await runCorrection(
            provider: .opencodeGoKey, script: [.reply(Self.agreedFix), .reply(Self.agreedFix)], gated: true)
        #expect(run.cueTexts == ["Fizbolt makes widgets.", "Fizbolt again."])
    }

    @Test func transcriptCorrectionFailureLeavesEpisodeUncorrectedAndNotDeferred() async throws {
        let corrected = try await runCorrection(
            provider: .opencodeGoKey, script: [.reply(Self.agreedFix), .reply(Self.agreedFix)])
        let run = try await runCorrection(provider: .opencodeGoKey, script: [.fail, .reply(Self.agreedFix)])
        #expect(run.cueTexts == ["Fizzbolt makes widgets.", "Fizzbolt again."])
        #expect(run.text == "Fizzbolt makes widgets. Fizzbolt again.")
        #expect(run.outcome == corrected.outcome)
        #expect(run.stages.contains("transcript.correct.skipped"))
        #expect(!run.stages.contains("transcript.correct.complete"))
        #expect(run.sender.labelRequestCount == 1)
        let unparsable = try await runCorrection(
            provider: .opencodeGoKey, script: [.reply("not json"), .reply(Self.agreedFix)])
        #expect(unparsable.cueTexts == run.cueTexts)
    }

    @Test func transcriptCorrectionRequestsAreNotCountedAgainstTheDailyCap() async throws {
        let run = try await runCorrection(
            provider: .opencodeGoKey, script: [.reply(Self.agreedFix), .reply(Self.agreedFix)])
        #expect(run.sender.correctionCount == 2)
        #expect(run.sender.labelRequestCount == 1)
        #expect(run.requestCount == 1)
    }

    @Test func transcriptCorrectionLeavesThePolicyDigestUnchanged() async throws {
        let corrected = try await runCorrection(
            provider: .opencodeGoKey, script: [.reply(Self.agreedFix), .reply(Self.agreedFix)])
        let uncorrected = try await runCorrection(provider: .opencodeGoKey, script: [.fail, .fail])
        #expect(corrected.digest == uncorrected.digest)
        let local = PodcastPreparationPipeline.policyDigest(
            PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true))
        #expect(local == "sha256:aba0d63d8fa246707f5baeaf453159ccda1392c7fc912c7c3ba4edb968c311ca")
    }
}
