import CryptoKit
import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Cloud prepare pipeline")
struct PodcastCloudPrepareTests {
    private static func spellingParityResponse() -> [String: Any] {
        var response = PodcastPreparationPipelineTests.Fixture.cuttingStubResponse()
        response["cues"] = [
            ["startSeconds": 0.0, "endSeconds": 3.0, "text": "Welcome back to the show."],
            ["startSeconds": 3.0, "endSeconds": 7.5, "text": "Guest Ada Love Lace mentions OnlyOne."],
        ]
        response["text"] = "Welcome back to the show.\nGuest Ada Love Lace mentions OnlyOne."
        return response
    }

    @Test func undownloadedEpisodeSavesRevisionTranscriptChaptersAndStatistics() async throws {
        let harness = try await CloudPrepareHarness()
        defer { harness.remove() }
        let pipeline = harness.pipeline()
        let start = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        try await harness.issuePendingTicket(policy: start.policy)
        #expect(try await harness.store.download(for: harness.episodeID) == nil)
        #expect(try await harness.store.readyRevision(for: harness.episodeID) == nil)

        let audioURL = try harness.writeCollectedAudio()
        let answer = try harness.collectAnswer(audioURL: audioURL)
        let statuses = StatusLog()
        let result = try await pipeline.saveCloudResult(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            answer: answer, onStatus: { statuses.append($0.stage, detail: $0.detail, fraction: $0.fraction) })

        let expectedHash = "sha256:" + CloudPrepareHarness.sha256Hex(CloudPrepareHarness.cutBytes)
        let ready = try #require(try await harness.store.readyRevision(for: harness.episodeID))
        #expect(ready.revision == result.revision)
        #expect(ready.revision.contentHash == expectedHash)
        #expect(ready.mediaURL.lastPathComponent == "\(ready.revision.revisionID.rawValue).mp3")
        #expect(FileManager.default.fileExists(atPath: ready.mediaURL.path))
        #expect(!FileManager.default.fileExists(atPath: audioURL.path))

        let download = try #require(try await harness.store.download(for: harness.episodeID))
        #expect(download.status == .completed)
        #expect(download.localURL == ready.mediaURL)
        #expect(download.contentHash == expectedHash)

        let transcript = try #require(try await harness.store.latestTranscript(for: harness.episodeID))
        #expect(transcript.revisionID == ready.revision.revisionID)
        #expect(transcript.cues?.count == 2)
        #expect(transcript.text?.contains("Welcome back") == true)

        let chapters = try #require(await harness.store.preparedPodcastChapters(
            for: harness.episodeID, revisionID: ready.revision.revisionID))
        #expect(chapters.chapters == [
            PodcastChapterMark(title: "Intro", startSeconds: 0.0),
            PodcastChapterMark(title: "Main", startSeconds: 3.5),
        ])

        let stats = try await harness.store.lifetimeStatistics()
        #expect(abs(stats.audioProcessedSeconds - 12.0) < 0.001)
        #expect(abs(stats.confirmedAdTimeRemovedSeconds - 4.5) < 0.001)

        let ticket = try #require(try await harness.store.workTicket(
            kind: .podcastPreparation, subjectID: harness.episodeID.rawValue))
        #expect(ticket.state == .succeeded)

        let outcome = try #require(try await harness.store.preparationOutcome(
            for: harness.episodeID, revisionID: ready.revision.revisionID))
        let expectedDigest = PodcastPreparationPipeline.policyDigest(
            start.policy, labelled: PodcastPreparationPipeline.cloudLabelledRunProvenance)
        #expect(outcome.policyDigest == expectedDigest)

        // Mac's own provider differs, yet Cloud digest in force stays current.
        harness.adPreferences.provider = .anthropicKey
        harness.adPreferences.modelID = "invented-other-model"
        let inForce = try #require(LabelledPolicyDigestInForce.digest(
            policy: harness.cloudPolicy(),
            input: RemoteLabellingInput(feedID: harness.feedID.rawValue, removeAds: true),
            preferences: harness.adPreferences, hasKey: true))
        #expect(!LabelledPolicyDigestInForce.isStale(recordedDigest: outcome.policyDigest, digestInForce: inForce))

        // Repeated call after success returns the stored result, counts nothing twice,
        // and drops the freshly collected copy of the audio.
        let again = try harness.writeCollectedAudio()
        let repeated = try await pipeline.saveCloudResult(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            answer: try harness.collectAnswer(audioURL: again))
        #expect(!FileManager.default.fileExists(atPath: again.path))
        #expect(FileManager.default.fileExists(atPath: ready.mediaURL.path))
        #expect(try await harness.store.lifetimeStatistics() == stats)
        #expect(repeated.adSegments == result.adSegments)
        #expect(repeated.adsMayRemain == result.adsMayRemain)
        #expect(repeated.warning == result.warning)
        #expect(repeated.revision == result.revision)
        #expect(repeated.transcript == result.transcript)
        #expect(repeated.adRemovalOutcome == result.adRemovalOutcome)
        #expect(repeated.removedSeconds == result.removedSeconds)
        #expect(statuses.stages.contains("pipeline.start"))
        #expect(statuses.stages.contains("pipeline.result"))
        #expect(statuses.stages.contains("ads.detect.span.1"))
    }

    @Test func sameTwoSpellingRepliesProduceIdenticalTranscriptOnCloudAndMacRoutes() async throws {
        let reply1 = #"{"replace":[{"from":"Love Lace","to":"Lovelace","rule":"a","why":"notes"},{"from":"OnlyOne","to":"OneOnly","rule":"d","why":"single"},{"from":"Sponsor","to":"Sponser","rule":"c","why":"cut ad"}],"unsure":[]}"#
        let reply2 = #"{"replace":[{"from":"Love Lace","to":"Lovelace","rule":"a","why":"notes"},{"from":"Sponsor","to":"Sponser","rule":"c","why":"cut ad"}],"unsure":[]}"#
        let retainedCues: [[String: Any]] = [
            ["startSeconds": 0.0, "endSeconds": 3.0, "text": "Welcome back to the show."],
            ["startSeconds": 3.0, "endSeconds": 7.5, "text": "Guest Ada Love Lace mentions OnlyOne."],
        ]
        let retainedText = "Welcome back to the show.\nGuest Ada Love Lace mentions OnlyOne."

        // 1. Existing Mac route with the exact same two replies.
        let macFixture = try await PodcastPreparationPipelineTests.Fixture(labelled: true)
        defer { macFixture.remove() }
        let macLabelling = try #require(macFixture.labelling)
        let macSpelling = TranscriptCorrectionPreferences(preferences: macLabelling.preferences.preferences)
        macSpelling.destination = .provider(.opencodeGoKey)
        macSpelling.isEnabled = true
        let macSender = SequenceLabellerSender([reply1, reply2])
        let macPipeline = PodcastPreparationPipeline(
            store: macFixture.store, workDirectory: macFixture.workDirectory,
            runner: LabelledOnlyRunner(base: WorkerStub(
                response: Self.spellingParityResponse(),
                writesCutAudio: PodcastPreparationPipelineTests.Fixture.cuttingAudio)),
            now: { CloudPrepareHarness.now }, labelling: macLabelling,
            transcriptCorrectionPreferences: macSpelling,
            transcriptCorrectionSenderFactory: { _ in macSender })
        let macResult = try await macPipeline.prepare(episodeID: macFixture.episodeID)

        // 2. Cloud save route with the exact same two replies.
        let cloud = try await CloudPrepareHarness()
        defer { cloud.remove() }
        cloud.enableProviderSpelling()
        let cloudPipeline = cloud.pipeline()
        let start = try await cloudPipeline.cloudRequest(
            episodeID: cloud.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: cloud.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        #expect(start.policy.cloudRequest?.spelling == .requested)
        #expect(start.modelRequests == 3)
        try await cloud.issuePendingTicket(policy: start.policy)
        let audioURL = try cloud.writeCollectedAudio()
        let answer = try cloud.collectAnswer(
            audioURL: audioURL, cues: retainedCues, text: retainedText,
            spelling: ["requested": true, "replies": [reply1, reply2], "failures": [NSNull(), NSNull()]])
        let cloudResult = try await cloudPipeline.saveCloudResult(
            episodeID: cloud.episodeID, requestID: CloudPrepareHarness.requestID, answer: answer)

        #expect(cloudResult.transcript.text == macResult.transcript.text)
        #expect(cloudResult.transcript.cues == macResult.transcript.cues)
        #expect(cloudResult.transcript.text?.contains("Ada Lovelace") == true)
        #expect(cloudResult.transcript.text?.contains("OnlyOne") == true)
    }

    @Test func missingOrMalformedSpellingRepliesSaveEpisodeUncorrected() async throws {
        let cases: [(name: String, spelling: Any?)] = [
            ("one-missing", ["requested": true, "replies": [#"{"replace":[{"from":"Love Lace","to":"Lovelace"}],"unsure":[]}"#, NSNull()], "failures": [NSNull(), "rate-limited"]]),
            ("one-malformed", ["requested": true, "replies": ["not-json", #"{"replace":[{"from":"Love Lace","to":"Lovelace"}],"unsure":[]}"#], "failures": [NSNull(), NSNull()]]),
            ("missing-object", nil),
            ("malformed-object", ["requested": true, "replies": [123, "bad"], "failures": []]),
        ]
        for testCase in cases {
            let harness = try await CloudPrepareHarness()
            defer { harness.remove() }
            harness.enableProviderSpelling()
            let pipeline = harness.pipeline()
            let start = try await pipeline.cloudRequest(
                episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
                policy: harness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
            try await harness.issuePendingTicket(policy: start.policy)
            let audioURL = try harness.writeCollectedAudio()
            let answer = try harness.collectAnswer(audioURL: audioURL, spelling: testCase.spelling)
            let statuses = StatusLog()
            let result = try await pipeline.saveCloudResult(
                episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
                answer: answer, onStatus: { statuses.append($0.stage) })

            #expect(result.transcript.text?.contains("Ada Love Lace") == true, "\(testCase.name)")
            #expect(statuses.stages.contains("transcript.correct.skipped"), "\(testCase.name)")
        }
    }

    @Test func crashBeforeSaveLeavesNoRevisionAndSecondCollectSaves() async throws {
        let harness = try await CloudPrepareHarness(
            chapterSource: try PodcastChapterSource(
                url: #require(URL(string: "https://feeds.example.test/chapters.json")),
                mediaType: PodcastChapterSource.jsonMediaType))
        defer { harness.remove() }

        let crashing = harness.pipeline(chapterLoader: StaticChapterLoader { throw CancellationError() })
        let start = try await crashing.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        try await harness.issuePendingTicket(policy: start.policy)

        let firstAudio = try harness.writeCollectedAudio()
        let firstAnswer = try harness.collectAnswer(audioURL: firstAudio)
        await #expect(throws: CancellationError.self) {
            _ = try await crashing.saveCloudResult(
                episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID, answer: firstAnswer)
        }
        #expect(try await harness.store.readyRevision(for: harness.episodeID) == nil)
        #expect(try await harness.store.download(for: harness.episodeID) == nil)
        #expect(!FileManager.default.fileExists(atPath: firstAudio.path))

        // Simulate a leftover file already moved to final destination before a crash.
        let outputHash = "sha256:" + CloudPrepareHarness.sha256Hex(CloudPrepareHarness.cutBytes)
        let revID = try await harness.store.resolvePodcastRevision(itemID: harness.episodeID, contentHash: outputHash)
        let finalDir = harness.store.mediaDirectory
            .appendingPathComponent("PodcastAudio", isDirectory: true)
            .appendingPathComponent(harness.episodeID.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: finalDir, withIntermediateDirectories: true)
        let preplaced = finalDir.appendingPathComponent(revID.rawValue + ".mp3")
        try CloudPrepareHarness.cutBytes.write(to: preplaced)

        let recovering = harness.pipeline()
        let secondAudio = try harness.writeCollectedAudio()
        let secondAnswer = try harness.collectAnswer(audioURL: secondAudio)
        let saved = try await recovering.saveCloudResult(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID, answer: secondAnswer)
        #expect(saved.revision.revisionID == revID)
        #expect(FileManager.default.fileExists(atPath: preplaced.path))
        #expect(!FileManager.default.fileExists(atPath: secondAudio.path))
    }

    @Test func linkedChaptersWinOverJobID3MarksAndFallBackWhenUnavailable() async throws {
        let source = try PodcastChapterSource(
            url: #require(URL(string: "https://feeds.example.test/chapters.json")),
            mediaType: PodcastChapterSource.jsonMediaType)
        let linkedJSON = Data(#"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Linked Intro"},{"startTime":9,"title":"Linked Part Two"}]}"#.utf8)

        let linkedHarness = try await CloudPrepareHarness(chapterSource: source)
        defer { linkedHarness.remove() }
        let linkedPipeline = linkedHarness.pipeline(chapterLoader: StaticChapterLoader { linkedJSON })
        let linkedStart = try await linkedPipeline.cloudRequest(
            episodeID: linkedHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: linkedHarness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        try await linkedHarness.issuePendingTicket(policy: linkedStart.policy)
        let linkedAudio = try linkedHarness.writeCollectedAudio()
        let linkedResult = try await linkedPipeline.saveCloudResult(
            episodeID: linkedHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            answer: try linkedHarness.collectAnswer(audioURL: linkedAudio))
        let storedLinked = try #require(await linkedHarness.store.preparedPodcastChapters(
            for: linkedHarness.episodeID, revisionID: linkedResult.revision.revisionID))
        #expect(storedLinked.chapters == [
            PodcastChapterMark(title: "Linked Intro", startSeconds: 0.0),
            PodcastChapterMark(title: "Linked Part Two", startSeconds: 4.5),
        ])

        // When linked fetch fails, the job's embedded ID3 chapter marks are used.
        let fallbackHarness = try await CloudPrepareHarness(chapterSource: source)
        defer { fallbackHarness.remove() }
        let fallbackPipeline = fallbackHarness.pipeline()
        let fallbackStart = try await fallbackPipeline.cloudRequest(
            episodeID: fallbackHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: fallbackHarness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        try await fallbackHarness.issuePendingTicket(policy: fallbackStart.policy)
        let fallbackAudio = try fallbackHarness.writeCollectedAudio()
        let fallbackResult = try await fallbackPipeline.saveCloudResult(
            episodeID: fallbackHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            answer: try fallbackHarness.collectAnswer(audioURL: fallbackAudio))
        let storedFallback = try #require(await fallbackHarness.store.preparedPodcastChapters(
            for: fallbackHarness.episodeID, revisionID: fallbackResult.revision.revisionID))
        #expect(storedFallback.chapters == [
            PodcastChapterMark(title: "Intro", startSeconds: 0.0),
            PodcastChapterMark(title: "Main", startSeconds: 3.5),
        ])
    }

    @Test func resultFromPreviousImageDigestSaves() async throws {
        let oldDigest = PodcastPreparationPipelineTests.cloudImageDigest
        let newDigest = PodcastPreparationPipelineTests.otherCloudImageDigest
        let harness = try await CloudPrepareHarness(imageDigest: oldDigest)
        defer { harness.remove() }
        let pipeline = harness.pipeline()
        let start = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        try await harness.issuePendingTicket(policy: start.policy)

        // Update deployed image on disk to a newer digest after the run started.
        _ = try PodcastPreparationPipelineTests.writeCloudConfig(in: harness.root, imageDigest: newDigest)

        let audioURL = try harness.writeCollectedAudio()
        let answer = try harness.collectAnswer(audioURL: audioURL, imageDigest: oldDigest)
        let result = try await pipeline.saveCloudResult(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID, answer: answer)
        #expect(result.revision.contentHash == "sha256:" + CloudPrepareHarness.sha256Hex(CloudPrepareHarness.cutBytes))

        let outcome = try #require(try await harness.store.preparationOutcome(
            for: harness.episodeID, revisionID: result.revision.revisionID))
        #expect(outcome.policyDigest == PodcastPreparationPipeline.policyDigest(
            start.policy, labelled: PodcastPreparationPipeline.cloudLabelledRunProvenance))
    }

    @Test func cloudRequestAllowsPromptsOnlyUnderConsentAndSettingsRules() async throws {
        let harness = try await CloudPrepareHarness()
        defer { harness.remove() }
        let pipeline = harness.pipeline()

        // 1. No Google consent: neither ad nor spelling prompt, and no loudness for not-sent.
        harness.enableProviderSpelling()
        let noConsent = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(evenOutVoiceLoudness: true), audioSeconds: 100.1, cloudConsent: false)
        #expect(noConsent.policy.cloudRequest == PodcastCloudRequestMark(
            requestID: CloudPrepareHarness.requestID, adFinding: .cloudNotConfirmed, spelling: .skipped))
        #expect(noConsent.modelRequests == 0)
        #expect(!String(describing: noConsent).contains("cdn.example.test"))
        #expect(!String(reflecting: noConsent).contains("cdn.example.test"))
        let noConsentJSON = try #require(try JSONSerialization.jsonObject(with: noConsent.prepareRequest) as? [String: Any])
        #expect(Set(noConsentJSON.keys) == ["schema", "enclosureAddress", "audioSeconds", "tokenBudget", "options"])
        #expect(noConsentJSON["tokenBudget"] as? Int == 1602)

        // A three-hour conversation (4,004 short cues) needs about 128,000 tokens for ad finding.
        let long = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(evenOutVoiceLoudness: true), audioSeconds: 10_747.6, cloudConsent: false)
        let longJSON = try #require(try JSONSerialization.jsonObject(with: long.prepareRequest) as? [String: Any])
        #expect(try #require(longJSON["tokenBudget"] as? Int) >= 150_000)
        let noConsentOptions = try #require(noConsentJSON["options"] as? [String: Any])
        #expect(noConsentOptions["adPromptHeader"] == nil)
        #expect(noConsentOptions["labellerPromptVersion"] == nil)
        #expect(noConsentOptions["spellingPromptHeader"] == nil)
        #expect(noConsentOptions["evenOutVoiceLoudness"] == nil)

        // 2. Unconfirmed show: no ad prompt, no loudness.
        harness.adPreferences.setConfirmed(feedID: harness.feedID.rawValue, false)
        let unconfirmed = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(evenOutVoiceLoudness: true), audioSeconds: 60, cloudConsent: true)
        #expect(unconfirmed.policy.cloudRequest?.adFinding == .notConfirmed)
        #expect(unconfirmed.policy.cloudRequest?.spelling == .requested)
        #expect(unconfirmed.modelRequests == 2)
        let unconfirmedOpts = try #require((try JSONSerialization.jsonObject(with: unconfirmed.prepareRequest) as? [String: Any])?["options"] as? [String: Any])
        #expect(unconfirmedOpts["adPromptHeader"] == nil)
        #expect(unconfirmedOpts["evenOutVoiceLoudness"] == nil)
        #expect((unconfirmedOpts["spellingPromptHeader"] as? String)?.hasSuffix("TRANSCRIPT:\n") == true)

        // 3. Spelling off, unsupported, and local each send no spellingPromptHeader.
        harness.adPreferences.setConfirmed(feedID: harness.feedID.rawValue, true)
        harness.spellingPreferences.isEnabled = false
        let spellingOff = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(removeAds: false, evenOutVoiceLoudness: true),
            audioSeconds: 60, cloudConsent: true)
        #expect(spellingOff.policy.cloudRequest?.adFinding == .adRemovalOff)
        #expect(spellingOff.policy.cloudRequest?.spelling == .off)
        #expect(spellingOff.modelRequests == 0)
        let offOpts = try #require((try JSONSerialization.jsonObject(with: spellingOff.prepareRequest) as? [String: Any])?["options"] as? [String: Any])
        #expect(offOpts["spellingPromptHeader"] == nil)
        #expect(offOpts["evenOutVoiceLoudness"] as? Bool == true)

        harness.defaults.set("future-unsupported-provider", forKey: TranscriptCorrectionPreferences.keyPrefix + "destination")
        let unsupported = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(), audioSeconds: 60, cloudConsent: true)
        #expect(unsupported.policy.cloudRequest?.spelling == .skipped)
        #expect(unsupported.modelRequests == 1)

        harness.spellingPreferences.destination = .local
        harness.spellingPreferences.isEnabled = true
        let localSpelling = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(), audioSeconds: 60, cloudConsent: true)
        #expect(localSpelling.policy.cloudRequest?.spelling == .local)
        #expect(localSpelling.modelRequests == 1)
        let localOpts = try #require((try JSONSerialization.jsonObject(with: localSpelling.prepareRequest) as? [String: Any])?["options"] as? [String: Any])
        #expect(localOpts["spellingPromptHeader"] == nil)
        #expect((localOpts["adPromptHeader"] as? String)?.hasSuffix("TRANSCRIPT:\n") == true)
        #expect(localOpts["labellerPromptVersion"] as? String == EpisodeLabeller.promptVersion)
    }

    @Test func failedAdFindingAndNotSentKeepOriginalAudioWithExpectedOutcomeAndJournal() async throws {
        // Failed ad finding keeps original and marks "Some ads may remain".
        let failedHarness = try await CloudPrepareHarness()
        defer { failedHarness.remove() }
        let failedPipeline = failedHarness.pipeline()
        let failedStart = try await failedPipeline.cloudRequest(
            episodeID: failedHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: failedHarness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        try await failedHarness.issuePendingTicket(policy: failedStart.policy)
        let failedAudio = try failedHarness.writeCollectedAudio(CloudPrepareHarness.sourceBytes)
        let failedAnswer = try failedHarness.collectAnswer(
            audioURL: failedAudio, outputBytes: CloudPrepareHarness.sourceBytes,
            outputChanged: false, adsOutcome: "failed", adsFailure: "rate-limited",
            workerReportOutcome: "disabled")
        let failedStop = StatusLog()
        let failedResult = try await failedPipeline.saveCloudResult(
            episodeID: failedHarness.episodeID, requestID: CloudPrepareHarness.requestID, answer: failedAnswer,
            onStatus: { failedStop.append($0.stage, detail: $0.evidence?.fields["kind"] ?? "") })
        #expect(failedStop.entries.filter { $0.stage == "ads.label.stop" }.map(\.detail) == ["wait-limit"])
        #expect(failedResult.adRemovalOutcome == "uncertain")
        #expect(failedResult.adsMayRemain)
        #expect(failedResult.warning?.hasPrefix("Some ads may remain:") == true)
        #expect(failedResult.revision.contentHash == "sha256:" + CloudPrepareHarness.sha256Hex(CloudPrepareHarness.sourceBytes))

        // Cloud consent off keeps original and journals ads.not-sent with cloud-not-confirmed.
        let notSentHarness = try await CloudPrepareHarness()
        defer { notSentHarness.remove() }
        let notSentPipeline = notSentHarness.pipeline()
        let notSentStart = try await notSentPipeline.cloudRequest(
            episodeID: notSentHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: notSentHarness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: false)
        try await notSentHarness.issuePendingTicket(policy: notSentStart.policy)
        let notSentAudio = try notSentHarness.writeCollectedAudio(CloudPrepareHarness.sourceBytes)
        let notSentAnswer = try notSentHarness.collectAnswer(
            audioURL: notSentAudio, outputBytes: CloudPrepareHarness.sourceBytes,
            outputChanged: false, adsOutcome: "off", workerReportOutcome: "disabled")
        let statuses = StatusLog()
        let notSentResult = try await notSentPipeline.saveCloudResult(
            episodeID: notSentHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            answer: notSentAnswer, onStatus: { statuses.append($0.stage, detail: $0.detail) })
        #expect(notSentResult.adRemovalOutcome == "disabled")
        #expect(!notSentResult.adsMayRemain)
        #expect(notSentResult.warning == RemoteLabellingNotSent.cloudNotConfirmed.warning)
        #expect(statuses.stages.contains("ads.not-sent"))

        // Local spelling failure never blocks saving the episode.
        let localSpellHarness = try await CloudPrepareHarness()
        defer { localSpellHarness.remove() }
        localSpellHarness.spellingPreferences.destination = .local
        localSpellHarness.spellingPreferences.isEnabled = true
        let failingLocalRunner = WorkerStub(response: [
            "ok": false, "code": "local-correction-unavailable", "message": "model missing",
        ])
        let localSpellPipeline = localSpellHarness.pipeline(runner: failingLocalRunner)
        let localStart = try await localSpellPipeline.cloudRequest(
            episodeID: localSpellHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: localSpellHarness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        #expect(localStart.policy.cloudRequest?.spelling == .local)
        try await localSpellHarness.issuePendingTicket(policy: localStart.policy)
        let localAudio = try localSpellHarness.writeCollectedAudio()
        let localResult = try await localSpellPipeline.saveCloudResult(
            episodeID: localSpellHarness.episodeID, requestID: CloudPrepareHarness.requestID,
            answer: try localSpellHarness.collectAnswer(audioURL: localAudio))
        #expect(localResult.transcript.text?.contains("Ada Love Lace") == true)
    }
}
