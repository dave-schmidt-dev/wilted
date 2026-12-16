import CryptoKit
import Darwin
import Foundation
import WiltedDomain

enum LocalTranscriptCorrectionError: Error, Equatable, Sendable {
    case emptyTranscript
    case inputTooLarge
    case modelUnavailable
    case modelChanged
    case malformedResponse
    case identityMismatch
    case incompleteResponse
    case workerFailed(code: String, message: String)
}

struct LocalTranscriptCorrectionRequest: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let operation: String
    let requestID: String
    let llmModel: String
    let expectedModelIdentity: String
    let instruction: String
    let episodeTitle: String
    let showNotes: String?
    let cues: [String]
}

/// Runs two measured local Gemma 4 E4B transcript-correction passes in the staged Python worker.
enum LocalTranscriptCorrection {
    static let expectedModelDirectory = "gemma-4-repaired"
    static let expectedModelFilename = "gemma-4-E4B_q4_0-it-2026-07-15-repaired.gguf"
    static let maximumModelBytes: Int64 = 16 * 1_024 * 1_024 * 1_024
    static let maximumInstructionUTF8Bytes = 32_768
    static let maximumEpisodeTitleUTF8Bytes = 4_096
    static let maximumShowNotesUTF8Bytes = 16_384
    static let maximumCueCount = Transcript.maximumCueCount
    static let maximumCueUTF8Bytes = TranscriptCue.maximumTextUTF8Bytes
    static let maximumTranscriptUTF8Bytes = Transcript.maximumTextUTF8Bytes
    static let maximumResponseBytes = 1_048_576
    static let maximumReplacementsPerReply = TranscriptCorrection.maximumReplacementsPerReply
    static let maximumOperandCharacters = TranscriptCorrection.maximumOperandCharacters
    static let maximumWhyCharacters = 120
    static let outputReservePerBatch = 2_048
    static let progressStage = "transcript.correct.wait"
    private static let allowedRules: Set<String> = ["a", "b", "c", "d", "e"]
    private static let passSeeds = [11, 29]
    // Python str.strip() also removes the four ASCII information separators.
    private static let workerWhitespace = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{1C}\u{1D}\u{1E}\u{1F}"))
    private static let workerFailureCodes: Set<String> = [
        "correction-invalid-request", "correction-input-too-large", "correction-model-unavailable",
        "correction-model-too-large", "correction-model-changed", "correction-seed-mismatch",
        "correction-config-mismatch", "correction-model-unfit", "correction-incomplete-output",
        "correction-invalid-output", "correction-output-overflow", "correction-context-unavailable",
        "correction-incomplete-coverage", "correction-admission-failed", "correction-cleanup-failed",
        "correction-load-failed", "correction-generation-failed", "correction-failed",
    ]

    static func run(
        episodeTitle: String,
        showNotes: String?,
        cues: [LabellerCue],
        runner: any PodcastPipelineRunning,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> ([TranscriptCorrection.Replacement], [TranscriptCorrection.Replacement]) {
        try await run(
            episodeTitle: episodeTitle, showNotes: showNotes, cues: cues,
            configuration: .resolved(), runner: runner, onStatus: onStatus
        )
    }

    static func run(
        episodeTitle: String,
        showNotes: String?,
        cues: [LabellerCue],
        configuration: TranscriptSummaryService.Configuration,
        requestID: UUID = UUID(),
        runner: any PodcastPipelineRunning,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> ([TranscriptCorrection.Replacement], [TranscriptCorrection.Replacement]) {
        try Task.checkCancellation()
        let instruction = TranscriptCorrection.instruction
        // Match Python's scalar count, then trim the new boundary before hashing and sending.
        let boundedNotes = showNotes.flatMap { raw -> String? in
            let cleaned = raw.trimmingCharacters(in: workerWhitespace)
            let prefix = cleaned.unicodeScalars.prefix(TranscriptCorrection.maximumShowNotesCharacters)
            let notes = String(prefix).trimmingCharacters(in: workerWhitespace)
            return notes.isEmpty ? nil : notes
        }
        let trimmedCues = try validatedInputs(
            instruction: instruction, episodeTitle: episodeTitle, boundedNotes: boundedNotes, cues: cues
        )
        let selectedModel = try validatedModelURL(configuration.modelURL)
        let binding = try await captureModel(selectedModel, requestID: requestID, onStatus: onStatus)
        try Task.checkCancellation()

        let request = LocalTranscriptCorrectionRequest(
            protocolVersion: 2,
            operation: "correctTranscript",
            requestID: requestID.uuidString.lowercased(),
            llmModel: selectedModel.path,
            expectedModelIdentity: binding.digest,
            instruction: instruction,
            episodeTitle: episodeTitle,
            showNotes: boundedNotes,
            cues: trimmedCues
        )
        let payload = try JSONEncoder().encode(request)
        onStatus(PodcastPreparationProgress(
            stage: progressStage, detail: "Checking names and spellings on this Mac", requestID: requestID
        ))
        let response = try await runner.run(request: payload) { progress in
            guard progress.requestID == requestID, progress.stage.hasPrefix("correction.") else { return }
            let fraction = progress.fraction.flatMap { $0.isFinite ? min(1.0, max(0.0, $0)) : nil }
            onStatus(PodcastPreparationProgress(
                stage: progressStage,
                detail: Self.progressDetail(for: progress.stage),
                fraction: fraction,
                requestID: requestID
            ))
        }
        try Task.checkCancellation()
        let checking = Task.detached(priority: .utility) { try binding.requireUnchanged(selectedModel) }
        try await withTaskCancellationHandler {
            try await checking.value
        } onCancel: {
            checking.cancel()
        }
        try Task.checkCancellation()

        let expectedInputDigest = inputDigest(
            instruction: instruction, episodeTitle: episodeTitle, showNotes: boundedNotes, cues: trimmedCues
        )
        let validated = try validate(
            response, request: request, expectedInputDigest: expectedInputDigest, binding: binding
        )
        try Task.checkCancellation()
        return validated
    }

    static func inputDigest(
        instruction: String, episodeTitle: String, showNotes: String?, cues: [String]
    ) -> String {
        var hash = SHA256()
        hash.update(data: Data("wilted-local-correction-v1\n".utf8))
        for field in [instruction, episodeTitle] {
            let bytes = Data(field.utf8)
            hash.update(data: Data("\(bytes.count):".utf8))
            hash.update(data: bytes)
            hash.update(data: Data("\n".utf8))
        }
        if let showNotes {
            let bytes = Data(showNotes.utf8)
            hash.update(data: Data("1:\(bytes.count):".utf8))
            hash.update(data: bytes)
            hash.update(data: Data("\n".utf8))
        } else {
            hash.update(data: Data("0:\n".utf8))
        }
        hash.update(data: Data("\(cues.count)\n".utf8))
        for cue in cues {
            let bytes = Data(cue.utf8)
            hash.update(data: Data("\(bytes.count):".utf8))
            hash.update(data: bytes)
            hash.update(data: Data("\n".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func validatedInputs(
        instruction: String, episodeTitle: String, boundedNotes: String?, cues: [LabellerCue]
    ) throws -> [String] {
        guard !cues.isEmpty else { throw LocalTranscriptCorrectionError.emptyTranscript }
        guard cues.count <= maximumCueCount else { throw LocalTranscriptCorrectionError.inputTooLarge }
        guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !instruction.contains("\0"), instruction.utf8.count <= maximumInstructionUTF8Bytes,
              !episodeTitle.contains("\0"), episodeTitle.utf8.count <= maximumEpisodeTitleUTF8Bytes else {
            throw LocalTranscriptCorrectionError.inputTooLarge
        }
        if let boundedNotes {
            guard !boundedNotes.contains("\0"), boundedNotes.utf8.count <= maximumShowNotesUTF8Bytes else {
                throw LocalTranscriptCorrectionError.inputTooLarge
            }
        }
        var trimmedCues: [String] = []
        trimmedCues.reserveCapacity(cues.count)
        var totalBytes = 0
        var hasNonEmptyCue = false
        for cue in cues {
            guard !cue.text.contains("\0") else { throw LocalTranscriptCorrectionError.inputTooLarge }
            let trimmed = cue.text.trimmingCharacters(in: workerWhitespace)
            let byteCount = trimmed.utf8.count
            guard byteCount <= maximumCueUTF8Bytes else { throw LocalTranscriptCorrectionError.inputTooLarge }
            totalBytes += byteCount
            guard totalBytes <= maximumTranscriptUTF8Bytes else { throw LocalTranscriptCorrectionError.inputTooLarge }
            if !trimmed.isEmpty { hasNonEmptyCue = true }
            trimmedCues.append(trimmed)
        }
        guard hasNonEmptyCue else { throw LocalTranscriptCorrectionError.emptyTranscript }
        return trimmedCues
    }

    private static func validatedModelURL(_ modelURL: URL) throws -> URL {
        try Task.checkCancellation()
        guard modelURL.isFileURL, modelURL.path.hasPrefix("/"),
              modelURL.pathExtension.lowercased() == "gguf", isExpectedGemmaPath(modelURL) else {
            throw LocalTranscriptCorrectionError.modelUnavailable
        }
        let resolved = modelURL.resolvingSymlinksInPath().standardizedFileURL
        guard isExpectedGemmaPath(resolved) else { throw LocalTranscriptCorrectionError.modelUnavailable }
        return resolved
    }

    private static func isExpectedGemmaPath(_ url: URL) -> Bool {
        url.lastPathComponent == expectedModelFilename
            && url.deletingLastPathComponent().lastPathComponent == expectedModelDirectory
    }

    private static func captureModel(
        _ selectedModel: URL, requestID: UUID,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> LocalCorrectionModelBinding {
        try Task.checkCancellation()
        onStatus(PodcastPreparationProgress(
            stage: progressStage, detail: "Verifying the local model on this Mac", requestID: requestID
        ))
        let hashing = Task.detached(priority: .utility) {
            try LocalCorrectionModelBinding.capture(selectedModel, requestID: requestID, onStatus: onStatus)
        }
        let binding = try await withTaskCancellationHandler {
            try await hashing.value
        } onCancel: {
            hashing.cancel()
        }
        try Task.checkCancellation()
        return binding
    }

    private static func progressDetail(for workerStage: String) -> String {
        switch workerStage {
        case "correction.model.verify": "Verifying the local model on this Mac"
        case "correction.wait", "correction.ads.model.wait", "correction.ads.model.release",
             "correction.ads.model.drain", "correction.ads.model.retry":
            "Waiting for the local model on this Mac"
        case "correction.load": "Loading the local model on this Mac"
        case "correction.pass.1": "Checking names and spellings on this Mac (pass 1 of 2)"
        case "correction.pass.2": "Checking names and spellings on this Mac (pass 2 of 2)"
        case "correction.complete": "Finished checking names and spellings on this Mac"
        default:
            workerStage.hasPrefix("correction.log.")
                ? "The local model reported a warning on this Mac"
                : "Checking names and spellings on this Mac"
        }
    }

    private static func validate(
        _ data: Data, request: LocalTranscriptCorrectionRequest, expectedInputDigest: String,
        binding: LocalCorrectionModelBinding
    ) throws -> ([TranscriptCorrection.Replacement], [TranscriptCorrection.Replacement]) {
        guard !data.isEmpty, data.count <= maximumResponseBytes,
              let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              rawObject["unsure"] == nil else {
            throw LocalTranscriptCorrectionError.malformedResponse
        }
        if let rawReplies = rawObject["replies"] as? [Any] {
            let allowedEntryKeys: Set<String> = ["from", "to", "rule", "why"]
            for rawReply in rawReplies {
                guard let entries = rawReply as? [[String: Any]],
                      entries.allSatisfy({ Set($0.keys).isSubset(of: allowedEntryKeys) }) else {
                    throw LocalTranscriptCorrectionError.malformedResponse
                }
            }
        }
        let response: CorrectionWorkerResponse
        do { response = try JSONDecoder().decode(CorrectionWorkerResponse.self, from: data) }
        catch { throw LocalTranscriptCorrectionError.malformedResponse }

        guard response.operation == request.operation, response.protocolVersion == request.protocolVersion,
              response.requestID == request.requestID else { throw LocalTranscriptCorrectionError.identityMismatch }
        guard response.ok else {
            guard let rawCode = response.code, !rawCode.isEmpty, response.message?.isEmpty == false else {
                throw LocalTranscriptCorrectionError.malformedResponse
            }
            let safeCode = Self.workerFailureCodes.contains(rawCode) ? rawCode : "correction-failed"
            throw LocalTranscriptCorrectionError.workerFailed(
                code: safeCode, message: "Local transcript correction failed."
            )
        }
        guard response.inputDigest == expectedInputDigest, response.modelIdentity == binding.digest else {
            throw LocalTranscriptCorrectionError.identityMismatch
        }
        let cueCount = request.cues.count
        guard response.coverage == "whole", response.inputCueCount == cueCount,
              let seeds = response.seeds, seeds == Self.passSeeds,
              let passRanges = response.passCueRanges, passRanges.count == 2,
              let tokens = response.completionTokens, tokens.count == 2,
              let replies = response.replies, replies.count == 2 else {
            throw LocalTranscriptCorrectionError.incompleteResponse
        }
        for passIndex in 0..<2 {
            let ranges = passRanges[passIndex]
            guard !ranges.isEmpty else { throw LocalTranscriptCorrectionError.incompleteResponse }
            var cursor = 0
            for range in ranges {
                guard range.count == 2, range[0] == cursor, range[1] > cursor, range[1] <= cueCount else {
                    throw LocalTranscriptCorrectionError.incompleteResponse
                }
                cursor = range[1]
            }
            guard cursor == cueCount else { throw LocalTranscriptCorrectionError.incompleteResponse }
            let maxTokens = ranges.count.multipliedReportingOverflow(by: outputReservePerBatch)
            guard !maxTokens.overflow, tokens[passIndex] >= ranges.count, tokens[passIndex] <= maxTokens.partialValue else {
                throw LocalTranscriptCorrectionError.incompleteResponse
            }
        }
        return (try validatedReply(replies[0]), try validatedReply(replies[1]))
    }

    private static func validatedReply(_ items: [WireReplacement]) throws -> [TranscriptCorrection.Replacement] {
        guard items.count <= maximumReplacementsPerReply else { throw LocalTranscriptCorrectionError.malformedResponse }
        var validated: [TranscriptCorrection.Replacement] = []
        validated.reserveCapacity(items.count)
        for item in items {
            let from = item.from.trimmingCharacters(in: .whitespacesAndNewlines)
            let to = item.to.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !from.isEmpty, !to.isEmpty,
                  item.from.unicodeScalars.count <= maximumOperandCharacters,
                  item.to.unicodeScalars.count <= maximumOperandCharacters,
                  !hasControlCharacter(item.from), !hasControlCharacter(item.to), !hasControlCharacter(item.why),
                  allowedRules.contains(item.rule), item.why.unicodeScalars.count <= maximumWhyCharacters else {
                throw LocalTranscriptCorrectionError.malformedResponse
            }
            validated.append(TranscriptCorrection.Replacement(from: from, to: to, rule: item.rule, why: item.why))
        }
        for leftIndex in validated.indices {
            for rightIndex in validated.indices where rightIndex > leftIndex {
                if proposalsConflict(validated[leftIndex], validated[rightIndex]) {
                    throw LocalTranscriptCorrectionError.malformedResponse
                }
            }
        }
        return validated
    }

    /// Mirror the local worker's conflict veto. Its keys ignore combining marks after
    /// canonical decomposition, but only byte-identical proposals count as duplicates.
    static func proposalsConflict(
        _ left: TranscriptCorrection.Replacement, _ right: TranscriptCorrection.Replacement
    ) -> Bool {
        func fold(_ text: String) -> String {
            text.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        func key(_ folded: String) -> String {
            let scalars = folded.decomposedStringWithCanonicalMapping.unicodeScalars
            return String(String.UnicodeScalarView(scalars.filter {
                switch $0.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .decimalNumber, .letterNumber, .otherNumber: true
                default: false
                }
            }))
        }
        let leftSource = fold(left.from), rightSource = fold(right.from)
        let leftKey = key(leftSource)
        if leftSource == rightSource || (!leftKey.isEmpty && leftKey == key(rightSource)) {
            return !left.from.utf8.elementsEqual(right.from.utf8) || !left.to.utf8.elementsEqual(right.to.utf8)
        }
        let leftWords = TranscriptCorrection.words(left.from).map(fold)
        let rightWords = TranscriptCorrection.words(right.from).map(fold)
        if isWordSubsequence(leftWords, of: rightWords) || isWordSubsequence(rightWords, of: leftWords) {
            let toLeft = key(fold(left.to)), toRight = key(fold(right.to))
            if toLeft.isEmpty || toRight.isEmpty { return !left.to.utf8.elementsEqual(right.to.utf8) }
            return !(toLeft.contains(toRight) || toRight.contains(toLeft))
        }
        return false
    }

    private static func isWordSubsequence(_ shorter: [String], of longer: [String]) -> Bool {
        guard !shorter.isEmpty, shorter.count <= longer.count else { return false }
        let span = shorter.count
        return (0...(longer.count - span)).contains { Array(longer[$0..<($0 + span)]) == shorter }
    }

    private static func hasControlCharacter(_ value: String) -> Bool {
        value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

private struct WireReplacement: Decodable {
    let from: String
    let to: String
    let rule: String
    let why: String
}

private struct CorrectionWorkerResponse: Decodable {
    let ok: Bool
    let protocolVersion: Int
    let operation: String
    let requestID: String
    let inputDigest: String?
    let modelIdentity: String?
    let coverage: String?
    let inputCueCount: Int?
    let seeds: [Int]?
    let passCueRanges: [[[Int]]]?
    let completionTokens: [Int]?
    let replies: [[WireReplacement]]?
    let code: String?
    let message: String?
}

private struct LocalCorrectionModelBinding: Sendable {
    private struct Identity: Equatable, Sendable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64

        init(_ status: stat) throws {
            guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  status.st_size > 0, status.st_size <= LocalTranscriptCorrection.maximumModelBytes else {
                throw LocalTranscriptCorrectionError.modelUnavailable
            }
            device = Int64(status.st_dev)
            inode = UInt64(status.st_ino)
            size = status.st_size
            modifiedSeconds = Int64(status.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(status.st_mtimespec.tv_nsec)
            changedSeconds = Int64(status.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(status.st_ctimespec.tv_nsec)
        }
    }

    let digest: String
    private let identity: Identity

    private static func identity(at url: URL) throws -> Identity {
        try url.withUnsafeFileSystemRepresentation { path in
            var status = stat()
            guard let path, lstat(path, &status) == 0 else { throw LocalTranscriptCorrectionError.modelUnavailable }
            return try Identity(status)
        }
    }

    static func capture(
        _ url: URL, requestID: UUID,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) throws -> Self {
        let before = try identity(at: url)
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw LocalTranscriptCorrectionError.modelUnavailable }
        defer { try? handle.close() }
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0, try Identity(status) == before else {
            throw LocalTranscriptCorrectionError.modelChanged
        }
        var hash = SHA256()
        var nextProgress = Date().addingTimeInterval(1)
        while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
            if Date() >= nextProgress {
                onStatus(PodcastPreparationProgress(
                    stage: LocalTranscriptCorrection.progressStage,
                    detail: "Verifying the local model on this Mac",
                    requestID: requestID
                ))
                nextProgress = Date().addingTimeInterval(1)
            }
        }
        guard fstat(handle.fileDescriptor, &status) == 0,
              try Identity(status) == before, try identity(at: url) == before else {
            throw LocalTranscriptCorrectionError.modelChanged
        }
        return Self(digest: hash.finalize().map { String(format: "%02x", $0) }.joined(), identity: before)
    }

    func requireUnchanged(_ url: URL) throws {
        try Task.checkCancellation()
        do {
            guard try Self.identity(at: url) == identity else { throw LocalTranscriptCorrectionError.modelChanged }
        } catch {
            throw LocalTranscriptCorrectionError.modelChanged
        }
    }
}
