import Foundation

/// What the worker's `cloud.execution` progress event says one execution cost.
struct WiltedCloudExecutionReport: Equatable, Sendable {
    static let stage = "cloud.execution"

    let executionName: String
    let seconds: Double
    /// True when the execution succeeded, so a result object was written and
    /// the job is paid for whether or not the transcript was saved locally.
    var succeeded = false

    /// Parses the event's JSON detail. Anything missing, non-finite or out of
    /// range is rejected, so a bad report leaves the worst-case reservation.
    static func parse(detail: String) -> WiltedCloudExecutionReport? {
        guard detail.utf8.count <= 4_096,
              let object = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any],
              let name = object["executionName"] as? String, !name.isEmpty, name.count <= 256,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let number = object["seconds"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let seconds = number.doubleValue
        let ceiling = Double(WiltedCloudPricing.taskTimeoutCapSeconds * 2)
        guard seconds.isFinite, seconds >= 0, seconds <= ceiling else { return nil }
        return WiltedCloudExecutionReport(
            executionName: name, seconds: seconds, succeeded: object["state"] as? String == "succeeded")
    }
}

/// What one worker progress event tells the ledger about a Cloud job.
struct WiltedCloudJobNote: Equatable, Sendable {
    var executionName: String?
    var requestID: String?
    /// The episode's source hash and the admitted image digest, from the job's start record.
    var sourceHash: String?
    var imageDigest: String?
    /// The worker saved the transcript (`cloud.saved`).
    var saved = false
    /// The execution succeeded (from the `cloud.execution` report).
    var succeeded = false

    /// A request ID the worker made (`uuid4`), or nil.
    private static func validRequestID(_ text: String?) -> String? {
        text.flatMap { $0.wholeMatch(of: #/[0-9A-Fa-f-]{36}/#) != nil ? $0 : nil }
    }

    /// Reads the worker's structured Cloud records. `cloud.run` is the job's start: its
    /// request ID is a field, and its detail is JSON with the source hash and image digest
    /// (free text, such as a poll line, is never read). `cloud.submitted` carries the
    /// execution name and request ID as fields; `cloud.submit-unconfirmed` and `cloud.saved`
    /// carry the request ID; `cloud.execution` carries them in its JSON detail. Any other
    /// stage is nil.
    static func parse(
        stage: String, detail: String, executionName: String? = nil, requestID: String? = nil
    ) -> WiltedCloudJobNote? {
        let id = validRequestID(requestID)
        switch stage {
        case "cloud.run":
            var note = WiltedCloudJobNote(executionName: nil, requestID: id)
            if detail.hasPrefix("{"), detail.utf8.count <= 1_024,
               let object = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any] {
                note.sourceHash = (object["sourceHash"] as? String).flatMap(boundedHash)
                note.imageDigest = (object["imageDigest"] as? String).flatMap {
                    $0.wholeMatch(of: #/sha256:[0-9a-f]{64}/#) != nil ? $0 : nil
                }
            }
            return note
        case "cloud.submitted":
            let name = executionName.flatMap { $0.wholeMatch(of: #/[a-z][a-z0-9-]{0,62}/#) != nil ? $0 : nil }
            return WiltedCloudJobNote(executionName: name, requestID: id)
        case "cloud.submit-unconfirmed":
            return WiltedCloudJobNote(executionName: nil, requestID: id)
        case "cloud.saved":
            return WiltedCloudJobNote(executionName: nil, requestID: id, saved: true)
        case WiltedCloudExecutionReport.stage:
            guard let report = WiltedCloudExecutionReport.parse(detail: detail) else { return nil }
            let object = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any]
            let reported = validRequestID(object?["requestID"] as? String)
            return WiltedCloudJobNote(
                executionName: report.executionName, requestID: reported, succeeded: report.succeeded)
        default:
            return nil
        }
    }

    /// Merges the notes of one run, newest first, into one note (the first value of each field wins).
    static func merged(_ notes: [WiltedCloudJobNote]) -> WiltedCloudJobNote {
        var merged = WiltedCloudJobNote(executionName: nil, requestID: nil)
        for note in notes.reversed() {
            merged.executionName = merged.executionName ?? note.executionName
            merged.requestID = merged.requestID ?? note.requestID
            merged.sourceHash = merged.sourceHash ?? note.sourceHash
            merged.imageDigest = merged.imageDigest ?? note.imageDigest
            merged.saved = merged.saved || note.saved
            merged.succeeded = merged.succeeded || note.succeeded
        }
        return merged
    }

    /// A source hash from the worker: short, printable, no spaces.
    private static func boundedHash(_ text: String) -> String? {
        guard !text.isEmpty, text.count <= 128,
              text.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }) else { return nil }
        return text
    }
}

/// One execution row carrying a prepare request ID, as `cloud-check` and
/// `cloud-discard` report it.
struct WiltedCloudPrepareExecution: Equatable, Sendable {
    var name: String?
    var startedAt: Date?
    var completedAt: Date?
    var state: String?

    var seconds: Double? {
        guard let startedAt, let completedAt, completedAt >= startedAt else { return nil }
        return completedAt.timeIntervalSince(startedAt)
    }
}

/// One billed model request's tokens from a prepare result's `usage` rows.
/// Thinking tokens are billed as output.
struct WiltedCloudPrepareUsage: Equatable, Sendable {
    var promptTokens: Int
    var answerTokens: Int
    var thinkingTokens: Int
}

/// What the tracker does about one failed prepare job code.
enum WiltedCloudPrepareFailureAnswer: Equatable, Sendable {
    case restartOnce
    case uploadPath
    case thisMac
    case failed
}

/// The fixed answers for prepare job failure codes. Every code the worker and
/// the `Server/` files can raise is listed (a test reads their sources); an
/// unlisted one is a failure with Retry.
enum WiltedCloudPrepareFailure {
    static let restartCodes: Set<String> = [
        "run-died", "run-timeout", "longer-than-stated", "gone",
    ]
    static let thisMacCodes: Set<String> = ["cloud-too-long"]
    /// The fetch, the decode or the length check failed in the job.
    static let uploadPathCodes: Set<String> = [
        // enclosure_fetch.py and public_fetch.py
        "connection_pin_mismatch", "content_encoding_rejected", "credential_path", "deadline_exceeded",
        "dns_failed", "dns_timeout", "empty_response", "http_status_rejected", "invalid_host",
        "invalid_response", "invalid_url", "ip_literal", "origin_not_allowlisted", "private_address",
        "private_host", "redirect_rejected", "response_too_large", "staging_write_failed",
        "transport_failed", "truncated_response", "unsafe_path", "unsupported_media_type",
        // ffmpeg.py, decoding
        "decoded_audio_empty", "ffmpeg_decode_failed", "ffmpeg_input_stalled",
        "invalid_pcm_alignment", "invalid_pcm_window", "pinned_ffmpeg_digest_mismatch",
        "pinned_ffmpeg_missing", "pinned_ffmpeg_unavailable", "pinned_ffmpeg_unusable",
        "pinned_ffmpeg_version_mismatch",
        // audio.py and the length check in prepare_job.py
        "invalid_source_audio", "source_audio_too_large", "unsupported_audio_type", "duration_unreadable",
    ]
    static let failedCodes: Set<String> = [
        // prepare_job.py, prepare_render.py and gemini.py
        "ai-unavailable", "bucket_invalid", "claim_failed", "execution_invalid", "image_digest_invalid",
        "prepare_failed", "prompt-too-large", "ready_size_mismatch", "ready_upload_failed", "refused",
        "render_failed", "render_timeout", "reply-too-large", "request_delete_failed", "request_invalid",
        "request_missing", "request_size_invalid", "request_unreadable", "result_too_large",
        "result_write_failed", "temporary", "transcription_failed", "transcription_timeout",
        "unusable-answer", "usage_invalid",
        // transcribe_job.py, speech.py, runtime.py and ffmpeg.py encoding
        "arguments_invalid", "byte_count_invalid", "byte_count_too_large", "cue_count_invalid",
        "cue_invalid", "duration_invalid", "duration_mismatch", "endpoint_rejected",
        "ffmpeg_encode_failed", "invalid_keep_map", "object_path_rejected", "object_read_incomplete",
        "object_read_short", "object_size_mismatch", "object_too_large", "output_too_large",
        "pinned_model_digest_mismatch", "pinned_model_missing", "pinned_speech_runtime_mismatch",
        "pinned_speech_runtime_missing", "rendered_audio_too_large", "request_id_invalid",
        "sha256_invalid", "sha256_mismatch", "speech_alignment_invalid", "speech_alignment_unavailable",
        "transcript_duration_mismatch", "transcript_size_limit", "unsupported_runtime_architecture",
        // The worker: cloud operations
        "audio-decode-failed", "cloud-auth", "cloud-download-invalid", "cloud-image-changed",
        "cloud-job-failed", "cloud-result-invalid", "cloud-store-unavailable", "cloud-timeout",
        "cloud-transcript-missing", "discard-unfinished", "invalid-request",
        // The worker: the render and the rest of the pipeline
        "ads-audit-missing", "ads-model-wait-failed", "ads-uncertain-output-invalid",
        "aligned-stt-model-required", "aligned-stt-required", "aligned-stt-unavailable",
        "aligned-timing-invalid", "aligned-timing-unavailable", "audio-missing", "bad-request",
        "cohere-provenance-mismatch", "cohere-revision-mismatch", "cohere-stt-failed",
        "cohere-untimed-transcript", "correction-failed", "cut-container-unsupported",
        "cut-duration-mismatch", "cut-output-alias", "cut-output-empty", "cut-output-missing",
        "cut-render-failed", "cut-render-timeout", "cut-tools-missing", "cut-unsafe",
        "labelled-cues-mismatch", "loudness-duration-changed", "loudness-input-invalid",
        "loudness-measure-failed", "loudness-output-empty", "loudness-target-unreachable",
        "output-duration-invalid", "probe-timeout", "protocol-version-required",
        "protocol-version-unsupported", "speech-episode-fault", "speech-service-waiting",
        "summary-admission-failed", "summary-cleanup-failed", "summary-context-unavailable",
        "summary-failed", "summary-generation-failed", "summary-invalid-request",
        "summary-model-changed", "summary-model-unavailable", "worker-failed",
    ]
    static let allCodes: Set<String> = restartCodes.union(thisMacCodes)
        .union(uploadPathCodes).union(failedCodes)

    static func answer(for code: String) -> WiltedCloudPrepareFailureAnswer {
        if thisMacCodes.contains(code) { return .thisMac }
        if uploadPathCodes.contains(code) { return .uploadPath }
        if restartCodes.contains(code) { return .restartOnce }
        return .failed
    }
}
