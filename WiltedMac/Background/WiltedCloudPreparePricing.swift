import Foundation
import WiltedProducer

/// What one Cloud prepare job costs and how long it may run. These mirror the
/// prepare section of `Producer/Workers/wilted_worker/constants.py` and
/// `cloud_prepare_task_timeout_seconds`.
enum WiltedCloudPreparePricing {
    static let transcriptionFloorSeconds = 600.0
    static let transcriptionAudioDivisor = 3.0
    static let transcriptionBaseSeconds = 300.0
    static let downloadTimeoutSeconds = 600.0
    static let aiRetryTimeoutSeconds = 600.0
    static let renderAudioDivisor = 10.0
    static let renderBaseSeconds = 300.0
    static let modelInputUSDPerMillionTokens = 1.50
    static let modelOutputUSDPerMillionTokens = 7.50
    static let tokensPerAudioSecond = PodcastPreparationPipeline.cloudTokensPerAudioSecond
    static let maxOutputTokens = 8_192
    static let transferUSDPerGiB = 0.12
    static let maxSourceBytes = 262_144_000
    static let maximumStatedAudioSeconds = 14_400.0
    static let reservedAudioHeadroomFactor = 1.25
    static let reservedAudioHeadroomSeconds = 300.0
    static let maximumReservedAudioSeconds = 14_400.0
    static let bytesPerAudioSecond = 16_000.0
    static let renderSizeAllowance = 1_000_000
    static let mebibyte = 1_048_576
    static let gibibyte = 1_073_741_824.0

    /// The run limit and reserved compute time for a request that carries
    /// `audioSeconds`, rounded up. The worker derives the task timeout from that
    /// same number. Unknown, zero, negative or non-finite means four hours.
    static func taskTimeoutSeconds(audioSeconds: TimeInterval?) -> Int {
        let audio: Double
        if let audioSeconds, audioSeconds.isFinite, audioSeconds > 0 {
            audio = min(audioSeconds, maximumReservedAudioSeconds)
        } else {
            audio = maximumReservedAudioSeconds
        }
        let transcription = max(
            transcriptionFloorSeconds, audio / transcriptionAudioDivisor + transcriptionBaseSeconds)
        let total = transcription + downloadTimeoutSeconds + aiRetryTimeoutSeconds
            + audio / renderAudioDivisor + renderBaseSeconds
        return Int(total.rounded(.up))
    }

    /// The audio length a request carries and its budgets are reserved for:
    /// stated length times 1.25 plus 300 s (inserted ads make most files longer
    /// than stated), at most four hours. Unknown means four hours.
    static func reservedAudioSeconds(statedAudioSeconds: TimeInterval?) -> Double {
        guard let statedAudioSeconds, statedAudioSeconds.isFinite, statedAudioSeconds > 0 else {
            return maximumReservedAudioSeconds
        }
        let reserved = statedAudioSeconds * reservedAudioHeadroomFactor + reservedAudioHeadroomSeconds
        return min(reserved, maximumReservedAudioSeconds)
    }

    /// The largest file one download can move: the bigger of the source's
    /// re-encoded bound and the audio-length bound, plus allowance, capped at
    /// the source bound. Mirrors `Server/prepare_render.py`'s output check.
    static func largestFileBytes(reservedAudioSeconds: Double) -> Int {
        let source = Double(maxSourceBytes)
        let bySource = source * 5 / 4 + Double(mebibyte)
        let byAudio = max(source * 5 / 4, reservedAudioSeconds * bytesPerAudioSecond * 5 / 4)
            + Double(renderSizeAllowance)
        return Int(min(bySource, byAudio))
    }

    static func transferUSD(bytes: Double) -> Double {
        guard bytes.isFinite, bytes > 0 else { return 0 }
        return bytes / gibibyte * transferUSDPerGiB
    }

    /// One more download of the largest file a run of this length can produce.
    static func largestTransferUSD(reservedAudioSeconds: Double) -> Double {
        transferUSD(bytes: Double(largestFileBytes(reservedAudioSeconds: reservedAudioSeconds)))
    }

    /// Worst case for one model request: the allowed input tokens per reserved
    /// audio second, plus the output cap (thinking included).
    static func modelRequestWorstCaseUSD(reservedAudioSeconds: Double) -> Double {
        let inputTokens = tokensPerAudioSecond * max(0, reservedAudioSeconds)
        return inputTokens / 1_000_000 * modelInputUSDPerMillionTokens
            + Double(maxOutputTokens) / 1_000_000 * modelOutputUSDPerMillionTokens
    }

    /// The reservation for one prepare run: compute timeout, allowed model
    /// requests, and two downloads of the largest allowed file.
    static func worstCaseUSD(reservedAudioSeconds reserved: Double, modelRequests: Int) -> Double {
        let compute = Double(taskTimeoutSeconds(audioSeconds: reserved)) * WiltedCloudPricing.usdPerExecutionSecond
        let model = Double(max(0, modelRequests)) * modelRequestWorstCaseUSD(reservedAudioSeconds: reserved)
        return compute + model + 2 * largestTransferUSD(reservedAudioSeconds: reserved)
    }

    static func worstCaseUSD(statedAudioSeconds: TimeInterval?, modelRequests: Int) -> Double {
        worstCaseUSD(
            reservedAudioSeconds: reservedAudioSeconds(statedAudioSeconds: statedAudioSeconds),
            modelRequests: modelRequests)
    }

    /// Settles one prepare entry from the executions, billed tokens and bytes
    /// that are known, keeping the worst case for anything missing. `nil`
    /// executions means nobody could say what ran.
    static func settlement(
        entry: WiltedCloudSpendEntry,
        executions: [WiltedCloudPrepareExecution]?,
        usage: [WiltedCloudPrepareUsage]?,
        unansweredRequests: Int?
    ) -> (usd: Double, seconds: Double) {
        let timeout = Double(entry.prepareTimeoutSeconds)
        guard let executions else {
            let seconds = Double(max(1, entry.prepareExecutionNames.count)) * timeout
            let known = seconds * WiltedCloudPricing.usdPerExecutionSecond
                + modelUSD(entry: entry, usage: usage, unanswered: unansweredRequests, hasRun: true)
                + transferUSD(entry: entry)
            return (max(entry.worstCaseUSD, known), seconds)
        }
        var all = executions
        let present = Set(executions.compactMap(\.name))
        for name in entry.prepareExecutionNames where !present.contains(name) {
            all.append(WiltedCloudPrepareExecution(name: name, startedAt: nil, completedAt: nil, state: nil))
        }
        let seconds = all.reduce(0.0) { total, execution in
            total + (execution.seconds.map { max(0, $0) } ?? timeout)
        }
        let model = modelUSD(entry: entry, usage: usage, unanswered: unansweredRequests, hasRun: !all.isEmpty)
        return (seconds * WiltedCloudPricing.usdPerExecutionSecond + model + transferUSD(entry: entry), seconds)
    }

    private static func billedUSD(_ usage: [WiltedCloudPrepareUsage]) -> Double {
        usage.reduce(0.0) { total, row in
            total + Double(max(0, row.promptTokens)) / 1_000_000 * modelInputUSDPerMillionTokens
                + Double(max(0, row.answerTokens) + max(0, row.thinkingTokens)) / 1_000_000
                    * modelOutputUSDPerMillionTokens
        }
    }

    private static func modelUSD(
        entry: WiltedCloudSpendEntry, usage: [WiltedCloudPrepareUsage]?, unanswered: Int?, hasRun: Bool
    ) -> Double {
        let perRequest = modelRequestWorstCaseUSD(
            reservedAudioSeconds: entry.reservedAudioSeconds ?? maximumReservedAudioSeconds)
        let planned = max(0, entry.modelRequests ?? 0)
        guard hasRun || usage != nil || unanswered != nil else { return 0 }
        guard let usage else { return Double(max(planned, unanswered ?? 0)) * perRequest }
        let missing = unanswered ?? max(0, planned - usage.count)
        return billedUSD(usage) + Double(max(0, missing)) * perRequest
    }

    /// Bytes are counted at the largest file when a download starts and
    /// corrected when it reports, so a lost reply stays at the worst case.
    private static func transferUSD(entry: WiltedCloudSpendEntry) -> Double {
        if let bytes = entry.bytesTransferred { return transferUSD(bytes: Double(max(0, bytes))) }
        let reserved = entry.reservedAudioSeconds ?? maximumReservedAudioSeconds
        return Double(max(0, entry.downloads ?? 0)) * largestTransferUSD(reservedAudioSeconds: reserved)
    }
}
