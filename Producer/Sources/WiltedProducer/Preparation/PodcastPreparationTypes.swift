import CryptoKit
import Foundation
import WiltedDomain

public enum PodcastPreparationError: Error, Equatable, LocalizedError, Sendable {
    case episodeNotDownloaded
    case workerUnavailable(String)
    case workerFailed(code: String, message: String)
    /// The worker's Python interpreter was interrupted while evaluating its
    /// own startup paths (CPython `getpath` hit `EINTR`) and aborted before
    /// the worker read its request or reported any progress. Nothing ran: no
    /// transcript pass, no provider request, no render. Distinct from an
    /// ordinary no-output crash so the caller can park and resume an eligible
    /// attempt instead of failing it; the raw stderr is never republished.
    case workerStartupInterrupted
    /// The caller durably parked the same generation after an early worker interruption.
    case workerStartupWaiting
    case workerTimedOut
    case malformedWorkerResponse(String)
    case preparedAudioUnreadable
    case readyAudioChanged
    case cancelled
    /// The labelling provider could not answer yet. The ticket is deferred until `until`,
    /// its journal generation stays open, and the run resumes later. `kind` is the failure's
    /// stable short name, or `daily-cap`.
    case labellerWaiting(until: Date, kind: String)
    /// The speech service did not recover within the worker's wait budget. A normal run's ticket is
    /// parked (`parkRunningWorkTicketForSpeechService`) with no failed journal row; a Prepare Again run
    /// instead ends cancelled with its ready audio kept. Either way this is not a failure.
    case speechServiceWaiting

    /// The worker code that means the speech service stayed down for the whole wait budget.
    public static let speechServiceWaitingCode = "speech-service-waiting"

    /// Whether a worker failure is the speech-service wait signal rather than a real fault.
    var isSpeechServiceWaitingFailure: Bool {
        if case .workerFailed(let code, _) = self { code == Self.speechServiceWaitingCode } else { false }
    }

    /// Whether this is the deferral signal rather than a failure.
    public var isLabellerWaiting: Bool {
        if case .labellerWaiting = self { true } else { false }
    }

    public var errorDescription: String? {
        switch self {
        case .episodeNotDownloaded: "Download the episode before preparing it."
        case .workerUnavailable(let detail):
            Self.formatDescription(
                prefix: "Wilted could not start the preparation pipeline",
                fallback: "Wilted could not start the preparation pipeline.",
                detail: detail
            )
        case .workerFailed(_, let message): "Preparation failed: \(message)"
        case .workerStartupInterrupted:
            "Wilted's preparation worker was interrupted while starting, before it could do any work."
        case .workerStartupWaiting: "The preparation worker could not start. Wilted will retry."
        case .workerTimedOut: "Preparation took too long and was stopped."
        case .malformedWorkerResponse(let detail):
            Self.formatDescription(
                prefix: "The preparation pipeline returned an unreadable result",
                fallback: "The preparation pipeline returned an unreadable result.",
                detail: detail
            )
        case .preparedAudioUnreadable: "The prepared audio could not be read back."
        case .readyAudioChanged: "The episode's audio changed while it was being prepared again."
        case .cancelled: "Preparation was cancelled."
        case .labellerWaiting: "The ad labeller is busy. Wilted will try again later."
        case .speechServiceWaiting: "The speech service is down. Wilted will try again when it is back."
        }
    }

    private static func formatDescription(prefix: String, fallback: String, detail: String) -> String {
        let collapsed = detail
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return fallback }
        let bounded: String
        if collapsed.count > 300 {
            bounded = String(collapsed.prefix(299)) + "…"
        } else {
            bounded = collapsed
        }
        return "\(prefix): \(bounded)."
    }
}

/// One advertisement the pipeline found, in the downloaded audio's own clock.
///
/// Kept for the report rather than for playback: once the audio is cut these
/// spans no longer exist in the file, and their value is telling the owner what
/// was removed and how confident the classifier was.
public struct PodcastAdSegment: Equatable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let label: String
    public let confidence: Double
    /// Paid advertising, house promotion, or credits -- what was removed, not
    /// which detector rule found it. A merged span reports the strongest kind
    /// present, so a paid read absorbed into a house promotion stays paid.
    ///
    /// The worker labels a span and names its kind separately, and the two do
    /// not agree: `effective_ad_spans` attributes a merged span the *first*
    /// overlapping nomination's label while taking the union of their kinds.
    /// Deriving the kind from the label here would put the first-label
    /// attribution back.
    public let kind: String

    /// What the worker reports for a span no nomination overlapped, and what
    /// a journal written before kinds existed decodes as. Both are unknown
    /// removals, and the conservative reading of an unknown removal is paid.
    public static let defaultKind = "paid advertising"
    public static let houseKind = "house promotion"
    public static let creditsKind = "credits"

    /// The taxonomy the worker publishes, strongest first. Ordering is the
    /// display order too: a summary that led with credits would bury the
    /// removal a listener actually cares about.
    public static let recognisedKinds = [defaultKind, houseKind, creditsKind]

    public init(
        startSeconds: Double, endSeconds: Double, label: String, confidence: Double,
        kind: String = PodcastAdSegment.defaultKind
    ) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.label = label
        self.confidence = confidence
        self.kind = kind
    }

    public var durationSeconds: Double { max(0, endSeconds - startSeconds) }
}

/// One span of the original audio that survived the cut, and where it landed.
///
/// Carried back from the worker so a listener's saved position can move onto
/// the prepared file rather than being discarded with the revision it belonged
/// to. Estimating from total removed time would be wrong: what matters is how
/// much was removed *before* the position, not in total.
public struct PodcastKeepInterval: Equatable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let outputStartSeconds: Double

    /// Where `seconds` on the original clock lands on the cut clock, or nil if
    /// it fell inside a removed advertisement. A position inside a shortened
    /// pause in `silence` moves to where the audio resumes after it.
    static func map(_ seconds: Double, through intervals: [PodcastKeepInterval],
                    silence: [Range<Double>] = []) -> Double? {
        guard !intervals.isEmpty else { return nil }
        for interval in intervals where seconds >= interval.startSeconds && seconds < interval.endSeconds {
            return interval.outputStartSeconds + (seconds - interval.startSeconds)
        }
        // Past the end of the last surviving span: the listener had finished
        // everything that remains, so the end of the file is the honest answer.
        if let last = intervals.last, seconds >= last.endSeconds {
            return last.outputStartSeconds + (last.endSeconds - last.startSeconds)
        }
        if silence.contains(where: { $0.contains(seconds) }),
           let next = intervals.first(where: { $0.startSeconds >= seconds }) {
            return next.outputStartSeconds
        }
        return nil
    }

    /// Where `seconds` on the cut file's clock was on the original's clock: the
    /// inverse of `map`.
    ///
    /// The cut file is the kept spans laid end to end, so every position in it
    /// lies inside exactly one span and the answer is exact. Past the end of
    /// the last span is the end of the original's last kept audio, and a
    /// position before zero is the start of the first.
    static func unmap(_ seconds: Double, through intervals: [PodcastKeepInterval]) -> Double? {
        guard let first = intervals.first, let last = intervals.last else { return nil }
        if seconds <= first.outputStartSeconds { return first.startSeconds }
        for interval in intervals {
            let length = interval.endSeconds - interval.startSeconds
            if seconds >= interval.outputStartSeconds, seconds < interval.outputStartSeconds + length {
                return interval.startSeconds + (seconds - interval.outputStartSeconds)
            }
        }
        // Only reachable past the end, or in the rounding gap between two
        // spans: the next span's start is where the audio resumes.
        if let next = intervals.first(where: { $0.outputStartSeconds >= seconds }) { return next.startSeconds }
        return last.endSeconds
    }

    /// `map`, except that a position inside a removed span lands where the
    /// programme resumes instead of being dropped. Preparing an episode again
    /// moves a listener who was inside what the new cut removes to the next
    /// audio they will hear, rather than losing their place.
    static func mapSnapping(_ seconds: Double, through intervals: [PodcastKeepInterval],
                            silence: [Range<Double>] = []) -> Double? {
        if let mapped = map(seconds, through: intervals, silence: silence) { return mapped }
        return intervals.first(where: { $0.startSeconds >= seconds })?.outputStartSeconds
    }
}

extension PodcastKeepInterval {
    /// A persisted timeline's kept span, in the shape `map` and `unmap` read.
    /// An extension, so the struct keeps its memberwise initializer.
    init(_ kept: PreparationStatus.PreparationTimeline.KeptInterval) {
        self.init(startSeconds: kept.originalStartSeconds, endSeconds: kept.originalEndSeconds,
                  outputStartSeconds: kept.outputStartSeconds)
    }
}

public struct PodcastPreparationProgress: Equatable, Sendable {
    public let stage: String
    public let detail: String
    public let fraction: Double?
    public let evidence: PreparationEvidence?
    public let requestID: UUID?
    /// The Cloud Run execution a `cloud.submitted` record names. Absent on every other record.
    public let executionName: String?

    public init(stage: String, detail: String = "", fraction: Double? = nil,
                evidence: PreparationEvidence? = nil, requestID: UUID? = nil, executionName: String? = nil) {
        self.stage = stage
        self.detail = detail
        self.fraction = fraction
        self.evidence = evidence
        self.requestID = requestID
        self.executionName = executionName
    }
}

extension PodcastPreparationProgress {
    /// Where this stage belongs in the journal the Processor page reads.
    ///
    /// The worker's vocabulary is its own -- it names transcript tiers and
    /// ffmpeg passes -- but the durable record has one shape for every kind of
    /// preparation, so a reader does not need to know which pipeline ran.
    var journalStage: PreparationStage {
        let parts = stage.split(separator: ".").map(String.init)
        switch (parts.first ?? stage, parts.count > 1 ? parts[1] : "") {
        case ("transcript", "published"): return .fetching
        case ("transcript", _): return .extracting
        case ("ads", _): return .assembling
        case ("audio", _): return .saving
        default: return .preparing
        }
    }
}

public struct PodcastPreparationResult: Sendable {
    public let revision: AudioRevision
    public let mediaURL: URL
    public let transcript: Transcript
    public let adSegments: [PodcastAdSegment]
    public let removedSeconds: Double
    public let adRemovalOutcome: String
    public let adsMayRemain: Bool
    /// The transcript source the worker used, retained when commit cannot save its cues.
    public let sourceTiming: TranscriptTiming
    public var warning: String? = nil
    public var audioWasCut: Bool { removedSeconds > 0 }

    /// The ad-check result and transcript source shown for the finished episode.
    public var summary: String {
        Self.summary(advertisements: adSegments.count, secondsRemoved: removedSeconds, timing: transcript.timing,
                     adRemovalOutcome: adRemovalOutcome, warning: warning, adsMayRemain: adsMayRemain,
                     hasText: transcript.availability == .available || transcript.availability == .stale,
                     sourceTiming: sourceTiming)
    }

    public static let readyLabel = "Ready"

    public static func adCheckLabel(outcome: String?, adsMayRemain: Bool = false) -> String {
        if outcome == "disabled" { return "Ad check skipped" }
        if outcome == "uncertain" || adsMayRemain { return "Some ads may remain" }
        if outcome == "noAds" { return "No ads found" }
        if outcome == "cut" { return "Ads removed" }
        return "Ad check skipped"
    }

    public static func summary(advertisements: Int, secondsRemoved: Double, timing: TranscriptTiming,
                               adRemovalOutcome: String? = nil, warning: String? = nil,
                               adsMayRemain: Bool = false, hasText: Bool? = nil,
                               sourceTiming: TranscriptTiming? = nil) -> String {
        var parts: [String] = [readyLabel]
        let outcome = adRemovalOutcome ?? (advertisements > 0 && secondsRemoved > 0 ? "cut" : nil)
        let adCheckLabel = Self.adCheckLabel(outcome: outcome, adsMayRemain: adsMayRemain)
        parts.append(adCheckLabel)
        if adCheckLabel == "Ad check skipped", adRemovalOutcome == "disabled",
           let warning, !warning.isEmpty {
            parts.append(warning)
        } else if adCheckLabel == "Some ads may remain" {
            if let reason = warningReason(warning) { parts.append(reason) }
            if advertisements > 0, secondsRemoved > 0 {
                parts.append("Ads removed")
                parts.append(removedSummary(advertisements: advertisements, secondsRemoved: secondsRemoved))
            }
        } else if adCheckLabel == "Ads removed", advertisements > 0, secondsRemoved > 0 {
            parts.append(removedSummary(advertisements: advertisements, secondsRemoved: secondsRemoved))
        }
        parts.append(transcriptStep(timing, hasText: hasText, sourceTiming: sourceTiming))
        return parts.joined(separator: " · ")
    }

    /// Formats a count when an older journal has no usable removal duration.
    public static func removedSummary(advertisements: Int, secondsRemoved: Double) -> String {
        let count = advertisements == 1 ? "1 ad" : "\(advertisements) ads"
        guard secondsRemoved.isFinite, secondsRemoved > 0, secondsRemoved < Double(Int.max) else { return count }
        return "\(count) (\(clock(secondsRemoved)))"
    }

    private static func warningReason(_ warning: String?) -> String? {
        guard let warning, warning.hasPrefix("Some ads may remain:") else { return nil }
        let reason = warning.dropFirst("Some ads may remain:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? nil : reason
    }

    public static func transcriptStep(
        _ timing: TranscriptTiming, hasText: Bool? = nil, sourceTiming: TranscriptTiming? = nil
    ) -> String {
        let hasSavedText = hasText ?? (timing != .none)
        if timing == .none, let sourceTiming, sourceTiming != .none {
            if hasSavedText {
                let source = sourceTiming == .aligned ? "audio" : "the feed"
                return "untimed transcript from \(source)"
            }
            return sourceTiming == .aligned ? "audio transcript unavailable" : "feed transcript unavailable"
        }
        return switch timing {
        case .published: hasSavedText ? "transcript from the feed" : "feed transcript unavailable"
        case .aligned: hasSavedText ? "transcript from audio" : "audio transcript unavailable"
        case .none: hasSavedText ? "untimed transcript" : "transcript unavailable"
        }
    }

    /// `h:mm:ss` at an hour or more, `m:ss` below it.
    static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0).rounded())
        let (hours, minutes, secs) = (total / 3600, (total % 3600) / 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }
}

/// The seam between the coordinator and the Python process.
///
/// Exists so the gate can exercise every decision this file makes without a
/// virtualenv, a four-gigabyte language model, or a GPU. The real runner is the
/// only part that needs any of those.
public protocol PodcastPipelineRunning: Sendable {
    func run(
        request: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data

    func codeRevision() async -> String?
}

extension PodcastPipelineRunning {
    public func codeRevision() async -> String? {
        nil
    }
}

public enum PodcastTranscriptPolicy: String, Codable, Equatable, Sendable {
    case bestAvailable
    case alwaysTranscribe
    case noLocalSTT
}

/// Which local speech-to-text model a new podcast preparation uses.
///
/// Parakeet remains the default so existing settings, snapshots and policy
/// digests keep their byte-for-byte meaning. Cohere is fixed 4-bit Q4 at its
/// pinned upstream revision regardless of the Parakeet precision preference.
public enum PodcastTranscriptionModel: String, Codable, Equatable, Sendable, CaseIterable {
    case parakeet
    case cohere2BQ4
    case cloud = "cloud-parakeet-0.6b-v3-int8"

    public static let cohere2BQ4ModelID = "cohere-transcribe-2.0-q4"
    public static let cohere2BQ4Revision = "46ce3bb1af85663f7e4fdb051325b734f49a3a26"
    public static let cohere2BQ4Repository = "nativ-community/cohere-transcribe-2.0-4bit"
    /// The cloud job's Parakeet 0.6B int8 identity, shared with the worker.
    public static let cloudModelID = "cloud-parakeet-0.6b-v3-int8"

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .parakeet
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The local Parakeet precision a new podcast preparation may use.
///
/// Both cases name a logical identity. Only the speech daemon resolves it to
/// the pinned bfloat16 snapshot; 8-bit asks the daemon to quantize that snapshot
/// on load. The 16-bit case keeps the legacy identity every saved transcript,
/// cache entry and older app request already names.
public enum PodcastTranscriptionPrecision: String, Codable, Equatable, Sendable, CaseIterable {
    case sixteenBit
    case eightBit

    /// The identity carried in worker requests, aligned-cache keys and replay.
    public var alignedTranscriptModel: String {
        switch self {
        case .sixteenBit: "mlx-community/parakeet-tdt-0.6b-v3"
        case .eightBit: "wilted/parakeet-tdt-0.6b-v3-int8"
        }
    }
}

/// Why a ticket waits for its download and then runs exactly its saved policy:
/// Google handed the episode to this Mac, or the owner asked to prepare a kept
/// episode that has no audio yet. Saved so a quit between download and
/// preparation loses nothing.
public enum PodcastKeptPreparationRoute: String, Codable, Equatable, Sendable {
    case uploadPath
    case thisMac
    case limitTakeover
    case local
}

/// The processing choices captured when one preparation job is admitted.
///
/// Passing this value into `prepare` keeps a queued job independent of later
/// preference changes. The default is the pipeline's legacy behavior.
public struct PodcastPreparationPolicySnapshot: Codable, Equatable, Sendable {
    public let transcriptPolicy: PodcastTranscriptPolicy
    /// The speech-to-text model chosen when this job was admitted.
    public let transcriptionModel: PodcastTranscriptionModel
    /// The Parakeet precision chosen when this job was admitted. Ignored when
    /// `transcriptionModel` is `.cohere2BQ4`, which is fixed Q4.
    public let transcriptionPrecision: PodcastTranscriptionPrecision
    /// The pinned model revision recorded when a job was admitted; nil for
    /// Parakeet. Cohere records its pinned revision and Cloud records the
    /// configured image digest, so a job waits under the exact model it was
    /// admitted with and is refused instead of mixing revisions between stages.
    public let transcriptionModelRevision: String?
    /// The validated Google Cloud job configuration admitted with a Cloud job.
    /// Nil for local models; a Cloud job without it fails closed.
    public let cloudTranscription: PodcastCloudTranscriptionConfig?
    /// The model name a saved JOB snapshot carried that this build does not know (a newer build
    /// wrote it). Nil for every snapshot this build can run. A snapshot with a value here is
    /// refused before any cache read or worker start; it is never read as Parakeet.
    public let unrecognizedTranscriptionModel: String?
    public let removeAds: Bool
    /// Whether the show's own promotion (its sponsor roll call, ad-free or
    /// Patreon pitches, events and webinars) is cut as well. Off by default:
    /// the detector otherwise keeps self-promotion as programme.
    public let removeSelfPromotion: Bool
    /// Whether to normalize the delivered audio to podcast listening level.
    /// Kept off unless a show opts in.
    public let evenOutVoiceLoudness: Bool
    /// True when this episode was handed over to this Mac because the 30-day
    /// Google Cloud spending limit was reached. Kept in the ticket's saved
    /// policy so a wait for Off-peak or a relaunch stays on this Mac even while
    /// Google Cloud remains selected. Absent (nil) for every normal snapshot.
    public let cloudLimitTakeover: Bool?
    /// The active Cloud prepare job request bound to a pending Cloud ticket.
    /// Absent (nil) for every local snapshot and every non-Cloud-prepare job.
    public let cloudRequest: PodcastCloudRequestMark?
    /// Absent (nil) unless this ticket is waiting for its own download.
    public let keptRoute: PodcastKeptPreparationRoute?

    public var isCloudLimitTakeover: Bool { cloudLimitTakeover == true }

    public static let defaultValue = PodcastPreparationPolicySnapshot(
        transcriptPolicy: .bestAvailable,
        removeAds: true
    )

    /// Copies every field exactly as given. A Cohere snapshot with no revision stays without
    /// one (never current); no initializer substitutes the pin, so a stored or derived policy
    /// can never be laundered into the current revision.
    public init(
        transcriptPolicy: PodcastTranscriptPolicy,
        transcriptionModel: PodcastTranscriptionModel,
        transcriptionPrecision: PodcastTranscriptionPrecision,
        transcriptionModelRevision: String?,
        cloudTranscription: PodcastCloudTranscriptionConfig?,
        removeAds: Bool,
        removeSelfPromotion: Bool = false,
        evenOutVoiceLoudness: Bool = false,
        cloudLimitTakeover: Bool? = nil,
        cloudRequest: PodcastCloudRequestMark? = nil,
        keptRoute: PodcastKeptPreparationRoute? = nil
    ) {
        self.keptRoute = keptRoute
        self.transcriptPolicy = transcriptPolicy
        self.transcriptionModel = transcriptionModel
        self.transcriptionPrecision = transcriptionPrecision
        // Parakeet carries no revision whatever is passed; Cohere and Cloud keep exactly
        // what they were given, and only Cloud carries its job configuration.
        self.transcriptionModelRevision =
            transcriptionModel == .cloud ? transcriptionModelRevision
            : transcriptionModel == .cohere2BQ4 ? transcriptionModelRevision : nil
        self.cloudTranscription = transcriptionModel == .cloud ? cloudTranscription : nil
        self.unrecognizedTranscriptionModel = nil
        self.removeAds = removeAds
        self.removeSelfPromotion = removeSelfPromotion
        self.evenOutVoiceLoudness = evenOutVoiceLoudness
        self.cloudLimitTakeover = cloudLimitTakeover == true ? true : nil
        self.cloudRequest = transcriptionModel == .cloud ? cloudRequest : nil
    }

    /// Admission: a new job records the pin this build serves (Cohere), the
    /// configured image digest (Cloud), or none (Parakeet). This is the only
    /// place the current pins enter a snapshot.
    public init(
        transcriptPolicy: PodcastTranscriptPolicy,
        transcriptionModel: PodcastTranscriptionModel = .parakeet,
        transcriptionPrecision: PodcastTranscriptionPrecision = .sixteenBit,
        cloudTranscription: PodcastCloudTranscriptionConfig? = nil,
        removeAds: Bool,
        removeSelfPromotion: Bool = false,
        evenOutVoiceLoudness: Bool = false,
        cloudLimitTakeover: Bool? = nil,
        cloudRequest: PodcastCloudRequestMark? = nil,
        keptRoute: PodcastKeptPreparationRoute? = nil
    ) {
        self.init(
            transcriptPolicy: transcriptPolicy, transcriptionModel: transcriptionModel,
            transcriptionPrecision: transcriptionPrecision,
            transcriptionModelRevision: transcriptionModel == .cohere2BQ4
                ? PodcastTranscriptionModel.cohere2BQ4Revision
                : transcriptionModel == .cloud ? cloudTranscription?.imageDigest : nil,
            cloudTranscription: cloudTranscription,
            removeAds: removeAds, removeSelfPromotion: removeSelfPromotion,
            evenOutVoiceLoudness: evenOutVoiceLoudness,
            cloudLimitTakeover: cloudLimitTakeover,
            cloudRequest: cloudRequest,
            keptRoute: keptRoute)
    }

    /// Returns a copy that waits for its download and then runs as saved.
    public func withKeptRoute(_ keptRoute: PodcastKeptPreparationRoute) -> PodcastPreparationPolicySnapshot {
        guard unrecognizedTranscriptionModel == nil else { return self }
        return PodcastPreparationPolicySnapshot(
            transcriptPolicy: transcriptPolicy,
            transcriptionModel: transcriptionModel,
            transcriptionPrecision: transcriptionPrecision,
            transcriptionModelRevision: transcriptionModelRevision,
            cloudTranscription: cloudTranscription,
            removeAds: removeAds,
            removeSelfPromotion: removeSelfPromotion,
            evenOutVoiceLoudness: evenOutVoiceLoudness,
            cloudLimitTakeover: cloudLimitTakeover,
            cloudRequest: cloudRequest,
            keptRoute: keptRoute)
    }

    /// Returns a copy with `cloudRequest` updated; ignored when the model is not Cloud
    /// or is unrecognized by this build.
    public func withCloudRequest(_ cloudRequest: PodcastCloudRequestMark?) -> PodcastPreparationPolicySnapshot {
        guard unrecognizedTranscriptionModel == nil else { return self }
        return PodcastPreparationPolicySnapshot(
            transcriptPolicy: transcriptPolicy,
            transcriptionModel: transcriptionModel,
            transcriptionPrecision: transcriptionPrecision,
            transcriptionModelRevision: transcriptionModelRevision,
            cloudTranscription: cloudTranscription,
            removeAds: removeAds,
            removeSelfPromotion: removeSelfPromotion,
            evenOutVoiceLoudness: evenOutVoiceLoudness,
            cloudLimitTakeover: cloudLimitTakeover,
            cloudRequest: cloudRequest,
            keptRoute: keptRoute)
    }

    /// This snapshot with its transcription fields taken from the setting in
    /// force when a run starts. Queued work never fixes where it transcribes:
    /// the model, precision, revision and Cloud configuration are replaced, and
    /// every other choice (transcript policy, ads, self-promotion, loudness) is
    /// kept. The rebuild goes through the admission initializer, so Cohere gets
    /// the pin this build serves and Cloud gets `cloudTranscription`'s image
    /// digest. Cloud with no configuration stays Cloud with no revision, which
    /// is never current and fails closed; it never falls back to a local model.
    /// A snapshot that names a model this build does not know is returned
    /// unchanged, so it still fails before any worker call.
    public func resolvedForRun(
        transcriptionModel: PodcastTranscriptionModel,
        precision: PodcastTranscriptionPrecision,
        cloudTranscription: PodcastCloudTranscriptionConfig?,
        cloudLimitTakeover: Bool? = nil
    ) -> PodcastPreparationPolicySnapshot {
        guard unrecognizedTranscriptionModel == nil else { return self }
        return PodcastPreparationPolicySnapshot(
            transcriptPolicy: transcriptPolicy, transcriptionModel: transcriptionModel,
            transcriptionPrecision: precision,
            cloudTranscription: transcriptionModel == .cloud ? cloudTranscription : nil,
            removeAds: removeAds, removeSelfPromotion: removeSelfPromotion,
            evenOutVoiceLoudness: evenOutVoiceLoudness,
            cloudLimitTakeover: cloudLimitTakeover ?? self.cloudLimitTakeover,
            cloudRequest: transcriptionModel == .cloud ? self.cloudRequest : nil,
            keptRoute: keptRoute)
    }

    /// The logical model identity this snapshot's worker requests must carry.
    public var alignedTranscriptModel: String {
        switch transcriptionModel {
        case .parakeet: transcriptionPrecision.alignedTranscriptModel
        case .cohere2BQ4: PodcastTranscriptionModel.cohere2BQ4ModelID
        case .cloud: PodcastTranscriptionModel.cloudModelID
        }
    }

    /// Whether the revision recorded at admission is the one this build serves.
    /// Parakeet has no recorded revision and is always current; an unknown
    /// model or a Cloud job without its admitted configuration is not.
    public var transcriptionRevisionIsCurrent: Bool {
        if unrecognizedTranscriptionModel != nil { return false }
        switch transcriptionModel {
        case .parakeet: return true
        case .cohere2BQ4: return transcriptionModelRevision == PodcastTranscriptionModel.cohere2BQ4Revision
        case .cloud:
            guard let revision = transcriptionModelRevision,
                  let cloudTranscription,
                  cloudTranscription.matchesAdmitted(revision: revision) else { return false }
            return true
        }
    }

    private enum CodingKeys: String, CodingKey {
        case transcriptPolicy, transcriptionModel, transcriptionPrecision, transcriptionModelRevision, removeAds,
             removeSelfPromotion, evenOutVoiceLoudness, cloudTranscription, cloudLimitTakeover, cloudRequest,
             keptRoute
    }

    /// Snapshots stored before an option existed carry no key and read as the
    /// historical Parakeet 16-bit default. Unrecognised model or precision
    /// values fall back rather than refusing the whole snapshot.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        transcriptPolicy = try container.decode(PodcastTranscriptPolicy.self, forKey: .transcriptPolicy)
        // An absent key is a legacy snapshot and reads as Parakeet. A key naming a model this build
        // does not know is kept as a marker so the job fails clearly instead of running as Parakeet.
        let rawModel = try? container.decodeIfPresent(String.self, forKey: .transcriptionModel)
        if let rawModel, let decodedModel = PodcastTranscriptionModel(rawValue: rawModel) {
            transcriptionModel = decodedModel
            unrecognizedTranscriptionModel = nil
        } else {
            transcriptionModel = .parakeet
            unrecognizedTranscriptionModel = rawModel
        }
        transcriptionPrecision = (try? container.decodeIfPresent(
            PodcastTranscriptionPrecision.self, forKey: .transcriptionPrecision)) ?? .sixteenBit
        // A Cohere or Cloud snapshot with no readable revision keeps nil, which is never current.
        if transcriptionModel == .cohere2BQ4 || transcriptionModel == .cloud
            || unrecognizedTranscriptionModel != nil {
            transcriptionModelRevision = try? container.decodeIfPresent(
                String.self, forKey: .transcriptionModelRevision)
        } else {
            transcriptionModelRevision = nil
        }
        if transcriptionModel == .cloud {
            cloudTranscription = try? container.decodeIfPresent(
                PodcastCloudTranscriptionConfig.self, forKey: .cloudTranscription)
        } else {
            cloudTranscription = nil
        }
        removeAds = try container.decode(Bool.self, forKey: .removeAds)
        removeSelfPromotion = try container.decodeIfPresent(Bool.self, forKey: .removeSelfPromotion) ?? false
        evenOutVoiceLoudness = try container.decodeIfPresent(Bool.self, forKey: .evenOutVoiceLoudness) ?? false
        let rawTakeover = try container.decodeIfPresent(Bool.self, forKey: .cloudLimitTakeover)
        cloudLimitTakeover = rawTakeover == true ? true : nil
        keptRoute = try? container.decodeIfPresent(PodcastKeptPreparationRoute.self, forKey: .keptRoute)
        // An unknown enum value fails decoding of the mark only; saving refuses a missing mark.
        if transcriptionModel == .cloud {
            cloudRequest = try? container.decodeIfPresent(
                PodcastCloudRequestMark.self, forKey: .cloudRequest)
        } else {
            cloudRequest = nil
        }
    }

    /// Optional keys are written only when non-default, so every Parakeet
    /// snapshot encodes to the exact bytes it produced before Cohere existed.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(transcriptPolicy, forKey: .transcriptPolicy)
        try container.encode(removeAds, forKey: .removeAds)
        if let unrecognizedTranscriptionModel {
            try container.encode(unrecognizedTranscriptionModel, forKey: .transcriptionModel)
        } else if transcriptionModel != .parakeet {
            try container.encode(transcriptionModel, forKey: .transcriptionModel)
        }
        if let transcriptionModelRevision {
            try container.encode(transcriptionModelRevision, forKey: .transcriptionModelRevision)
        }
        if transcriptionModel == .cloud, let cloudTranscription {
            try container.encode(cloudTranscription, forKey: .cloudTranscription)
        }
        if transcriptionPrecision != .sixteenBit {
            try container.encode(transcriptionPrecision, forKey: .transcriptionPrecision)
        }
        if removeSelfPromotion { try container.encode(true, forKey: .removeSelfPromotion) }
        if evenOutVoiceLoudness { try container.encode(true, forKey: .evenOutVoiceLoudness) }
        if cloudLimitTakeover == true { try container.encode(true, forKey: .cloudLimitTakeover) }
        if let keptRoute { try container.encode(keptRoute, forKey: .keptRoute) }
        if transcriptionModel == .cloud, let cloudRequest {
            try container.encode(cloudRequest, forKey: .cloudRequest)
        }
    }

    /// Whether serialized snapshot bytes carry a non-null `cloudRequest` that could not decode.
    static func hasUnreadableCloudRequest(in data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["cloudRequest"], !(raw is NSNull) else { return false }
        guard let markData = try? JSONSerialization.data(withJSONObject: raw) else { return true }
        return (try? JSONDecoder().decode(PodcastCloudRequestMark.self, from: markData)) == nil
    }
}
