import CryptoKit
import Foundation
import Testing
@testable import WiltedProducer

@Suite("Local transcript correction")
struct LocalTranscriptCorrectionTests {
    @Test func sourceResolverIncludesLocalTranscriptCorrectionModule() throws {
        let entry = "Workers/wilted_worker/transcript_correction.py"
        #expect(PodcastPipelineSourceResolver.requiredBundleFiles.contains(entry))

        let resources = OwnedTestTemp.root.appendingPathComponent("wilted-correction-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: resources) }
        let bundleRoot = resources.appending(path: "WiltedWorker", directoryHint: .isDirectory)
        for relative in PodcastPipelineSourceResolver.requiredBundleFiles where relative != entry {
            let fileURL = bundleRoot.appending(path: relative)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("# synthetic\n".utf8).write(to: fileURL)
        }
        #expect(PodcastPipelineSourceResolver.missingBundleFiles(resourcesURL: resources) == [entry])

        let correctionFile = bundleRoot.appending(path: entry)
        try Data("# synthetic\n".utf8).write(to: correctionFile)
        #expect(PodcastPipelineSourceResolver.missingBundleFiles(resourcesURL: resources).isEmpty)
    }

    @Test func sendsVersionedRequestWithInstructionBoundedNotesAndAcceptsTwoCompleteReplies() async throws {
        let fixture = try LocalCorrectionModelFixture()
        defer { fixture.remove() }
        let runner = LocalCorrectionReplyRunner()
        let cues = [
            LabellerCue(id: 0, start: 0, end: 2, text: "  Welcome Amadei from cafe\u{301} 🌱.  "),
            LabellerCue(id: 1, start: 2, end: 4, text: "Grums joined later."),
        ]
        let oversizedNotes = "Guest bio: Dario Amodei. " + String(repeating: "n", count: 4_500)
        let id = UUID()

        let (first, second) = try await LocalTranscriptCorrection.run(
            episodeTitle: "Invented Show 水",
            showNotes: oversizedNotes,
            cues: cues,
            configuration: fixture.configuration,
            requestID: id,
            runner: runner,
            onStatus: { _ in }
        )

        #expect(first == [
            TranscriptCorrection.Replacement(from: "Amadei", to: "Amodei", rule: "a", why: "spelled Amodei in notes"),
            TranscriptCorrection.Replacement(from: "Grums", to: "Grummz", rule: "c", why: "known handle"),
        ])
        #expect(second == [
            TranscriptCorrection.Replacement(from: "Amadei", to: "Amodei", rule: "a", why: "notes spelling"),
        ])
        let agreed = TranscriptCorrection.agreeingCandidates(first, second)
        #expect(agreed.candidates.map(\.from) == ["Amadei"])
        #expect(agreed.held == 1)

        let rawRequest = try #require(await runner.lastRequest())
        let object = try #require(try JSONSerialization.jsonObject(with: rawRequest) as? [String: Any])
        #expect(object["protocolVersion"] as? Int == 2)
        #expect(object["operation"] as? String == "correctTranscript")
        #expect(object["requestID"] as? String == id.uuidString.lowercased())
        #expect(object["llmModel"] as? String == fixture.model.resolvingSymlinksInPath().path)
        #expect(object["expectedModelIdentity"] as? String == fixture.digest)
        #expect(object["instruction"] as? String == TranscriptCorrection.instruction)
        #expect(object["episodeTitle"] as? String == "Invented Show 水")
        let sentNotes = try #require(object["showNotes"] as? String)
        #expect(sentNotes.count == TranscriptCorrection.maximumShowNotesCharacters)
        #expect(object["cues"] as? [String] == ["Welcome Amadei from cafe\u{301} 🌱.", "Grums joined later."])
        #expect(object["audioPath"] == nil)
    }

    @Test func localInputMatchesPythonAfterTruncationAndTrimming() async throws {
        let fixture = try LocalCorrectionModelFixture()
        defer { fixture.remove() }
        let runner = LocalCorrectionReplyRunner()
        let prefix = String(repeating: "x", count: 3_999)
        _ = try await LocalTranscriptCorrection.run(
            episodeTitle: "Synthetic Episode", showNotes: prefix + " suffix",
            cues: [LabellerCue(id: 0, start: 0, end: 1, text: "\u{1F}Agree\u{1F}")],
            configuration: fixture.configuration, runner: runner, onStatus: { _ in }
        )
        let data = try #require(await runner.lastRequest())
        let request = try JSONDecoder().decode(LocalTranscriptCorrectionRequest.self, from: data)
        #expect(request.showNotes == prefix)
        #expect(request.cues == ["Agree"])
        // The paired Python fixture uses this short instruction to isolate input framing.
        #expect(LocalTranscriptCorrection.inputDigest(
            instruction: "Check spelling", episodeTitle: request.episodeTitle,
            showNotes: request.showNotes, cues: request.cues
        ) == "04577eb79da33e7333b0b1ebff57d50e119dcaf538889fd5a4131098569f6210")
    }

    @Test func emitsOnlyTranscriptCorrectWaitWithCuratedLocalDetailsAndMatchingRequestID() async throws {
        let fixture = try LocalCorrectionModelFixture()
        defer { fixture.remove() }
        let id = UUID()
        let log = LocalCorrectionProgressLog()
        let cues = [LabellerCue(id: 0, start: 0, end: 1, text: "PRIVATE TRANSCRIPT SENTINEL")]

        _ = try await LocalTranscriptCorrection.run(
            episodeTitle: "Episode",
            showNotes: nil,
            cues: cues,
            configuration: fixture.configuration,
            requestID: id,
            runner: LocalCorrectionReplyRunner(),
            onStatus: { log.append($0) }
        )

        let events = log.values
        #expect(events.count >= 5)
        #expect(events.allSatisfy { $0.stage == "transcript.correct.wait" && $0.requestID == id })
        #expect(events.allSatisfy { $0.detail.contains("on this Mac") })
        #expect(events.allSatisfy { !$0.detail.contains(";") && !$0.detail.contains(":") })
        #expect(events.allSatisfy { !$0.detail.contains("PRIVATE TRANSCRIPT") && !$0.detail.contains("wrong") })
        #expect(events.contains { $0.detail == "Checking names and spellings on this Mac (pass 1 of 2)" && $0.fraction == 0.5 })
        #expect(events.contains { $0.detail == "Checking names and spellings on this Mac (pass 2 of 2)" && $0.fraction == 1.0 })
    }

    @Test func missingWrongOrEmptyModelsAndInvalidOrOversizedInputsNeverDispatch() async throws {
        let fixture = try LocalCorrectionModelFixture()
        defer { fixture.remove() }
        let runner = LocalCorrectionReplyRunner()
        let validCues = [LabellerCue(id: 0, start: 0, end: 1, text: "Valid cue.")]

        await #expect(throws: LocalTranscriptCorrectionError.emptyTranscript) {
            try await LocalTranscriptCorrection.run(
                episodeTitle: "Title", showNotes: nil, cues: [],
                configuration: fixture.configuration, runner: runner, onStatus: { _ in }
            )
        }
        await #expect(throws: LocalTranscriptCorrectionError.emptyTranscript) {
            try await LocalTranscriptCorrection.run(
                episodeTitle: "Title", showNotes: nil,
                cues: [LabellerCue(id: 0, start: 0, end: 1, text: " \n ")],
                configuration: fixture.configuration, runner: runner, onStatus: { _ in }
            )
        }
        await #expect(throws: LocalTranscriptCorrectionError.inputTooLarge) {
            try await LocalTranscriptCorrection.run(
                episodeTitle: String(repeating: "t", count: 4_097), showNotes: nil, cues: validCues,
                configuration: fixture.configuration, runner: runner, onStatus: { _ in }
            )
        }
        await #expect(throws: LocalTranscriptCorrectionError.inputTooLarge) {
            try await LocalTranscriptCorrection.run(
                episodeTitle: "Title", showNotes: nil,
                cues: [LabellerCue(id: 0, start: 0, end: 1, text: String(repeating: "c", count: 8_193))],
                configuration: fixture.configuration, runner: runner, onStatus: { _ in }
            )
        }
        await #expect(throws: LocalTranscriptCorrectionError.inputTooLarge) {
            try await LocalTranscriptCorrection.run(
                episodeTitle: "Title", showNotes: nil,
                cues: (0...20_000).map { LabellerCue(id: $0, start: 0, end: 1, text: "x") },
                configuration: fixture.configuration, runner: runner, onStatus: { _ in }
            )
        }

        let otherGGUF = fixture.root.appendingPathComponent("other-model.gguf")
        try Data("other model".utf8).write(to: otherGGUF)
        let wrongVariant = fixture.model.deletingLastPathComponent().appendingPathComponent("gemma-4-12B.gguf")
        try Data("wrong variant".utf8).write(to: wrongVariant)
        let symlinkRoot = fixture.root.appendingPathComponent("escaped-link/gemma-4-repaired", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkRoot, withIntermediateDirectories: true)
        let symlinkedGemma = symlinkRoot.appendingPathComponent(LocalTranscriptCorrection.expectedModelFilename)
        try FileManager.default.createSymbolicLink(at: symlinkedGemma, withDestinationURL: otherGGUF)

        let rejectedModels = [
            URL(string: "https://example.test/gemma-4-E4B_q4_0-it-2026-07-15-repaired.gguf")!,
            fixture.root.appendingPathComponent("missing/gemma-4-repaired/\(LocalTranscriptCorrection.expectedModelFilename)"),
            otherGGUF,
            wrongVariant,
            symlinkedGemma,
            fixture.root,
        ]
        for badModel in rejectedModels {
            await #expect(throws: LocalTranscriptCorrectionError.modelUnavailable) {
                try await LocalTranscriptCorrection.run(
                    episodeTitle: "Title", showNotes: nil, cues: validCues,
                    configuration: .init(modelURL: badModel), runner: runner, onStatus: { _ in }
                )
            }
        }

        try Data().write(to: fixture.model)
        await #expect(throws: LocalTranscriptCorrectionError.modelUnavailable) {
            try await LocalTranscriptCorrection.run(
                episodeTitle: "Title", showNotes: nil, cues: validCues,
                configuration: fixture.configuration, runner: runner, onStatus: { _ in }
            )
        }
        #expect(await runner.lastRequest() == nil)
    }

    @Test(arguments: LocalCorrectionReplyFault.allCases)
    fileprivate func rejectsMalformedMismatchedPartialConflictingOrUnsureStagedReplies(
        fault: LocalCorrectionReplyFault
    ) async throws {
        let fixture = try LocalCorrectionModelFixture()
        defer { fixture.remove() }
        if fault == .validRuleE {
            let cue = LabellerCue(id: 0, start: 0, end: 1, text: "Visit example.com/slash/offer.")
            let (first, second) = try await LocalTranscriptCorrection.run(
                episodeTitle: "Episode", showNotes: nil, cues: [cue],
                configuration: fixture.configuration,
                runner: LocalCorrectionReplyRunner(fault: fault), onStatus: { _ in }
            )
            let expected = TranscriptCorrection.Replacement(
                from: "example.com/slash/offer", to: "example.com/offer",
                rule: "e", why: "redundant spoken slash"
            )
            #expect(first == [expected])
            #expect(second == [expected])
            return
        }
        let cues = [
            LabellerCue(id: 0, start: 0, end: 2, text: "First line with Amadei."),
            LabellerCue(id: 1, start: 2, end: 4, text: "Second line with Senisha Zetz."),
        ]
        await #expect(throws: LocalTranscriptCorrectionError.self) {
            try await LocalTranscriptCorrection.run(
                episodeTitle: "Invented Episode", showNotes: "Invented notes", cues: cues,
                configuration: fixture.configuration,
                runner: LocalCorrectionReplyRunner(fault: fault), onStatus: { _ in }
            )
        }
    }

    @Test(arguments: [LocalCorrectionReplyFault.workerFailure, .modelLoadFailure])
    fileprivate func workerFailureUsesOnlyRecognizedCodesAndFixedMessages(fault: LocalCorrectionReplyFault) async throws {
        let fixture = try LocalCorrectionModelFixture()
        defer { fixture.remove() }
        do {
            _ = try await LocalTranscriptCorrection.run(
                episodeTitle: "Episode", showNotes: nil,
                cues: [LabellerCue(id: 0, start: 0, end: 1, text: "Synthetic cue.")],
                configuration: fixture.configuration,
                runner: LocalCorrectionReplyRunner(fault: fault), onStatus: { _ in }
            )
            Issue.record("The worker failure was accepted")
        } catch let error as LocalTranscriptCorrectionError {
            let expectedCode = fault == .modelLoadFailure ? "correction-load-failed" : "correction-failed"
            #expect(error == .workerFailed(code: expectedCode, message: "Local transcript correction failed."))
            #expect(!String(describing: error).contains("PRIVATE"))
        }
    }

    @Test func samePathModelReplacementDuringWorkerWaitIsRejected() async throws {
        let fixture = try LocalCorrectionModelFixture()
        defer { fixture.remove() }
        let runner = SuspendedLocalCorrectionRunner()
        let cues = [LabellerCue(id: 0, start: 0, end: 1, text: "Actual cue.")]
        let task = Task {
            try await LocalTranscriptCorrection.run(
                episodeTitle: "Episode", showNotes: nil, cues: cues,
                configuration: fixture.configuration, runner: runner, onStatus: { _ in }
            )
        }
        await runner.waitUntilStarted()
        try Data("mutated local gemma model bytes".utf8).write(to: fixture.model)
        try await runner.release()
        await #expect(throws: LocalTranscriptCorrectionError.modelChanged) { try await task.value }
    }

    @Test func cancellationBeforeOrDuringRunNeverReturnsAcceptedResult() async throws {
        let fixture = try LocalCorrectionModelFixture()
        defer { fixture.remove() }
        let cues = [LabellerCue(id: 0, start: 0, end: 1, text: "Actual cue.")]

        let immediateRunner = LocalCorrectionReplyRunner()
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await LocalTranscriptCorrection.run(
                episodeTitle: "Episode", showNotes: nil, cues: cues,
                configuration: fixture.configuration, runner: immediateRunner, onStatus: { _ in }
            )
        }
        await #expect(throws: CancellationError.self) { try await preCancelled.value }
        #expect(await immediateRunner.lastRequest() == nil)

        let suspendedRunner = SuspendedLocalCorrectionRunner()
        let inFlight = Task {
            try await LocalTranscriptCorrection.run(
                episodeTitle: "Episode", showNotes: nil, cues: cues,
                configuration: fixture.configuration, runner: suspendedRunner, onStatus: { _ in }
            )
        }
        await suspendedRunner.waitUntilStarted()
        inFlight.cancel()
        try await suspendedRunner.release()
        await #expect(throws: CancellationError.self) { try await inFlight.value }
    }
}

private func localCorrectionDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private struct LocalCorrectionModelFixture {
    let root: URL
    let model: URL
    let digest: String
    let configuration: TranscriptSummaryService.Configuration

    init() throws {
        root = OwnedTestTemp.root.appendingPathComponent("wilted-local-correction-\(UUID().uuidString)")
        let dir = root.appendingPathComponent(LocalTranscriptCorrection.expectedModelDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        model = dir.appendingPathComponent(LocalTranscriptCorrection.expectedModelFilename)
        let bytes = Data("synthetic gemma-4-e4b repaired gguf; no inference".utf8)
        try bytes.write(to: model)
        digest = localCorrectionDigest(bytes)
        configuration = TranscriptSummaryService.Configuration.resolved(environment: ["LOCAL_MODELS_DIR": root.path])
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private enum LocalCorrectionReplyFault: String, CaseIterable, Sendable {
    case invalidJSON, oversizedPayload, wrongVersion, wrongOperation, wrongRequestID, uppercaseRequestID
    case workerFailure, modelLoadFailure, wrongInputDigest, wrongModelIdentity
    case partialCoverage, wrongCueCount, omittedFinalCue, cueRangeGap, cueRangeOverlap, emptyCueRanges
    case singlePassRanges, duplicateSeeds, singleSeed, unexpectedSeeds, zeroTokens, excessiveTokens, singleReplyOnly
    case overflow129Replacements, emptyOperand, oversizedOperand, oversizedWhy, invalidRule
    case formatControl, oversizedScalarOperand, oversizedScalarReason
    case extraEntryField, unprocessedUnsureField, conflictingCrossBatchEditsInReply, conflictingContainedSourceInReply
    case validRuleE
}

private actor LocalCorrectionReplyRunner: PodcastPipelineRunning {
    let fault: LocalCorrectionReplyFault?
    private var recordedRequest: Data?

    init(fault: LocalCorrectionReplyFault? = nil) {
        self.fault = fault
    }

    func lastRequest() -> Data? { recordedRequest }

    func run(
        request: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        recordedRequest = request
        let input = try JSONSerialization.jsonObject(with: request) as! [String: Any]
        let id = UUID(uuidString: input["requestID"] as! String)!
        onProgress(PodcastPreparationProgress(
            stage: "correction.ads.model.wait",
            detail: "waiting for shared GPU inference lock; PRIVATE TRANSCRIPT SENTINEL",
            requestID: id
        ))
        onProgress(PodcastPreparationProgress(stage: "correction.load", detail: "Loading", requestID: id))
        onProgress(PodcastPreparationProgress(stage: "correction.pass.1", fraction: 0.5, requestID: id))
        onProgress(PodcastPreparationProgress(stage: "correction.pass.2", fraction: 1.0, requestID: id))
        onProgress(PodcastPreparationProgress(stage: "correction.pass.1", detail: "wrong id", requestID: UUID()))
        onProgress(PodcastPreparationProgress(stage: "correction.pass.1", detail: "wrong unbound"))
        onProgress(PodcastPreparationProgress(stage: "summary.generate", detail: "wrong op", requestID: id))
        return try Self.reply(request, fault: fault)
    }

    static func reply(_ request: Data, fault: LocalCorrectionReplyFault? = nil) throws -> Data {
        if fault == .invalidJSON { return Data("not JSON".utf8) }
        if fault == .oversizedPayload {
            return Data(repeating: 0x20, count: LocalTranscriptCorrection.maximumResponseBytes + 1)
        }
        let input = try JSONSerialization.jsonObject(with: request) as! [String: Any]
        let instruction = input["instruction"] as! String
        let title = input["episodeTitle"] as! String
        let notes = input["showNotes"] as? String
        let cues = input["cues"] as! [String]
        let cueCount = cues.count
        let modelPath = input["llmModel"] as! String

        var result: [String: Any] = [
            "ok": true,
            "protocolVersion": 2,
            "operation": "correctTranscript",
            "requestID": input["requestID"]!,
            "inputDigest": LocalTranscriptCorrection.inputDigest(
                instruction: instruction, episodeTitle: title, showNotes: notes, cues: cues
            ),
            "modelIdentity": localCorrectionDigest(try Data(contentsOf: URL(fileURLWithPath: modelPath))),
            "coverage": "whole",
            "inputCueCount": cueCount,
            "seeds": [11, 29],
            "passCueRanges": [[[0, cueCount]], [[0, cueCount]]],
            "completionTokens": [14, 12],
            "replies": [
                [
                    ["from": "Amadei", "to": "Amodei", "rule": "a", "why": "spelled Amodei in notes"],
                    ["from": "Grums", "to": "Grummz", "rule": "c", "why": "known handle"],
                ],
                [
                    ["from": "Amadei", "to": "Amodei", "rule": "a", "why": "notes spelling"],
                ],
            ],
        ]

        switch fault {
        case .invalidJSON, .oversizedPayload, nil:
            break
        case .wrongVersion:
            result["protocolVersion"] = 1
        case .wrongOperation:
            result["operation"] = "summary"
        case .wrongRequestID:
            result["requestID"] = UUID().uuidString.lowercased()
        case .uppercaseRequestID:
            result["requestID"] = (input["requestID"] as! String).uppercased()
        case .workerFailure, .modelLoadFailure:
            result["ok"] = false
            result["code"] = fault == .modelLoadFailure ? "correction-load-failed" : "PRIVATE ERROR CODE SENTINEL"
            result["message"] = "PRIVATE WORKER ERROR SENTINEL"
        case .wrongInputDigest:
            result["inputDigest"] = String(repeating: "a", count: 64)
        case .wrongModelIdentity:
            result["modelIdentity"] = String(repeating: "b", count: 64)
        case .partialCoverage:
            result["coverage"] = "partial"
        case .wrongCueCount:
            result["inputCueCount"] = cueCount - 1
        case .omittedFinalCue:
            result["passCueRanges"] = [[[0, cueCount - 1]], [[0, cueCount]]]
        case .cueRangeGap:
            result["passCueRanges"] = [[[1, cueCount]], [[0, cueCount]]]
        case .cueRangeOverlap:
            result["passCueRanges"] = [[[0, cueCount], [0, cueCount]], [[0, cueCount]]]
        case .emptyCueRanges:
            result["passCueRanges"] = [[[Int]](), [[0, cueCount]]]
        case .singlePassRanges:
            result["passCueRanges"] = [[[0, cueCount]]]
        case .duplicateSeeds:
            result["seeds"] = [11, 11]
        case .singleSeed:
            result["seeds"] = [11]
        case .unexpectedSeeds:
            result["seeds"] = [13, 31]
        case .zeroTokens:
            result["completionTokens"] = [0, 5]
        case .excessiveTokens:
            result["completionTokens"] = [2_049, 5]
        case .singleReplyOnly:
            result["replies"] = [[["from": "Amadei", "to": "Amodei", "rule": "a", "why": "ok"]]]
        case .overflow129Replacements:
            let overflow = (0..<129).map {
                ["from": "Name\($0)", "to": "Fixed\($0)", "rule": "c", "why": "ok"]
            }
            result["replies"] = [overflow, []]
        case .emptyOperand:
            result["replies"] = [[["from": " ", "to": "Amodei", "rule": "a", "why": "ok"]], []]
        case .formatControl:
            result["replies"] = [[["from": "ab\u{200D}c", "to": "abc", "rule": "a", "why": "ok"]], []]
        case .oversizedScalarOperand:
            let name = String(repeating: "e\u{301}", count: 65)
            result["replies"] = [[["from": name, "to": "abc", "rule": "a", "why": "ok"]], []]
        case .oversizedScalarReason:
            let reason = String(repeating: "e\u{301}", count: 61)
            result["replies"] = [[["from": "abc", "to": "def", "rule": "a", "why": reason]], []]
        case .oversizedOperand:
            result["replies"] = [[["from": String(repeating: "a", count: 129), "to": "b", "rule": "a", "why": "ok"]], []]
        case .oversizedWhy:
            result["replies"] = [[["from": "Amadei", "to": "Amodei", "rule": "a", "why": String(repeating: "w", count: 121)]], []]
        case .invalidRule:
            result["replies"] = [[["from": "Amadei", "to": "Amodei", "rule": "x", "why": "ok"]], []]
        case .extraEntryField:
            result["replies"] = [[["from": "Amadei", "to": "Amodei", "rule": "a", "why": "ok", "unsure": true]], []]
        case .unprocessedUnsureField:
            result["unsure"] = [["name": "Senisha Zetz", "line": 2]]
        case .conflictingCrossBatchEditsInReply:
            result["replies"] = [
                [
                    ["from": "Amadei", "to": "Amodei", "rule": "c", "why": "batch 1"],
                    ["from": "Amadei", "to": "Amadeus", "rule": "c", "why": "batch 2"],
                ],
                [],
            ]
        case .validRuleE:
            let pair = ["from": "example.com/slash/offer", "to": "example.com/offer",
                        "rule": "e", "why": "redundant spoken slash"]
            result["replies"] = [[pair], [pair]]
        case .conflictingContainedSourceInReply:
            result["replies"] = [
                [
                    ["from": "Amadei", "to": "Amodei", "rule": "c", "why": "batch 1"],
                    ["from": "Dario Amadei", "to": "Dario Amadeus", "rule": "c", "why": "batch 2"],
                ],
                [],
            ]
        }
        return try JSONSerialization.data(withJSONObject: result)
    }
}

private actor SuspendedLocalCorrectionRunner: PodcastPipelineRunning {
    private var request: Data?
    private var result: CheckedContinuation<Data, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func run(
        request: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        self.request = request
        started?.resume()
        started = nil
        return await withCheckedContinuation { result = $0 }
    }

    func waitUntilStarted() async {
        if request != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func release() throws {
        let data = try LocalCorrectionReplyRunner.reply(request!)
        result?.resume(returning: data)
        result = nil
    }
}

private final class LocalCorrectionProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [PodcastPreparationProgress] = []

    func append(_ value: PodcastPreparationProgress) {
        lock.lock()
        recorded.append(value)
        lock.unlock()
    }

    var values: [PodcastPreparationProgress] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}
