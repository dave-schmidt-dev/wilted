import Foundation
import WiltedProducer

/// A Cloud retry that must wait: an earlier job for the episode is not settled and its
/// state could not be confirmed, so submitting again could bill the same episode twice.
/// `reason` is plain and bounded, safe for the window record.
struct WiltedCloudRetryBlocked: Error, Equatable, LocalizedError, Sendable {
    static let cause = "An earlier Cloud job is not settled"
    let reason: String

    init(reason: String = "An earlier Cloud job for this episode is not settled yet, so Wilted waits.") {
        self.reason = String(reason.prefix(WiltedCloudSpendRefusal.maximumReasonCharacters))
    }

    var errorDescription: String? { reason }
}

/// Reconciles an episode's earlier Cloud jobs before a retry reserves a new one (W-INV-053).
/// The caller holds `cloud-job.lock`, so no other process runs a job or settles an entry meanwhile.
///
/// - A job that started with no execution name (the submit reply was lost, or Quit hit during
///   execute) asks the worker's `findExecution`. Only `absent` releases its reservation;
///   `found` adopts the name; anything else keeps the worst case and blocks the retry.
/// - A named job that is still open is described. One that ended is settled (the launch
///   reconciler's logic, limited to this episode); one that still runs is never cancelled or
///   resubmitted over, and blocks the retry.
/// - A paid result nobody saved (the job succeeded, no `cloud.saved`) for the same source hash
///   and image digest runs the worker's `reuseRequestID`: no upload, no execute, just a
///   download, the usual validation and a save. The retry then reads the saved transcript.
struct WiltedCloudRetryReconciler: Sendable {
    typealias Ask = @Sendable (PodcastCloudReconcileRequest) async -> PodcastCloudReconcileAnswer

    /// What a pass did, by count.
    struct Counts: Equatable, Sendable {
        var released = 0
        var adopted = 0
        var reused = 0
        /// A paid result that could never be saved (gone or unusable), set aside.
        var abandoned = 0
    }

    enum Outcome: Equatable, Sendable {
        case proceed(Counts)
        case blocked(WiltedCloudRetryBlocked)
    }

    let directory: URL
    let configURL: URL
    let gcloud: WiltedGcloudRunner
    let ask: Ask
    /// The admitted Cloud configuration the worker's questions run against.
    let cloud: PodcastCloudTranscriptionConfig
    let now: @Sendable () -> Date

    init(
        directory: URL, configURL: URL, gcloud: @escaping WiltedGcloudRunner, ask: @escaping Ask,
        cloud: PodcastCloudTranscriptionConfig, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.configURL = configURL
        self.gcloud = gcloud
        self.ask = ask
        self.cloud = cloud
        self.now = now
    }

    /// `sourceHash` and `audioURL` are the episode's downloaded source; with either missing,
    /// no paid result is reused (it could not be checked against this audio).
    func reconcile(
        episodeID: String, sourceHash: String?, audioURL: URL?, imageDigest: String?
    ) async -> Outcome {
        let ledger = WiltedCloudSpendLedger(directory: directory)
        var counts = Counts()
        // An unreadable ledger is the admission's to refuse, with its own typed reason.
        guard FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(WiltedCloudSpendLedger.fileName).path),
              let first = try? await ledger.entries(now: now()) else { return .proceed(counts) }

        // 1. Unconfirmed submits: ask before anything is released.
        for entry in first where entry.episodeID == episodeID && entry.isTranscribe && entry.isUnconfirmed {
            guard let requestID = entry.requestID else { continue }
            switch await ask(PodcastCloudReconcileRequest(
                mode: .findExecution, requestID: requestID, startedAt: entry.jobStartedAt ?? entry.reservedAt,
                cloud: cloud)) {
            case let .found(executionName):
                if (try? await ledger.adopt(id: entry.id, executionName: executionName, now: now())) != nil {
                    counts.adopted += 1
                } else {
                    return .blocked(WiltedCloudRetryBlocked())
                }
            case .absent:
                if (try? await ledger.release(id: entry.id, now: now())) != nil {
                    counts.released += 1
                } else {
                    return .blocked(WiltedCloudRetryBlocked())
                }
            default:
                // `unknown` never releases: the job may exist and be billing.
                return .blocked(WiltedCloudRetryBlocked(
                    reason: "An earlier Cloud job for this episode could not be confirmed, so Wilted waits."))
            }
        }

        // 2. Named jobs that are still open: describe, cancel and settle them.
        if (try? await ledger.entries(now: now()))?.contains(where: {
            $0.episodeID == episodeID && $0.isTranscribe && !$0.isSettled && $0.executionName != nil
        }) == true {
            await WiltedCloudReconciler(
                directory: directory, configURL: configURL, runner: gcloud, reservedBefore: now(),
                onlyEpisodeID: episodeID, cancelsRunning: false, now: now
            ).reconcile()
        }
        guard let second = try? await ledger.entries(now: now()) else { return .blocked(WiltedCloudRetryBlocked()) }
        if second.contains(where: { $0.episodeID == episodeID && $0.isTranscribe && !$0.isSettled && $0.executionName != nil }) {
            return .blocked(WiltedCloudRetryBlocked(
                reason: "An earlier Cloud job for this episode may still be running, so Wilted waits."))
        }

        // 3. Paid results nobody saved: reuse them for this very source and image.
        guard let sourceHash, let audioURL, let imageDigest else { return .proceed(counts) }
        let paid = second.filter {
            $0.episodeID == episodeID && $0.isTranscribe && $0.isPaidUnsaved
                && $0.sourceHash == sourceHash && $0.imageDigest == imageDigest
        }.sorted { $0.reservedAt > $1.reservedAt }
        for entry in paid {
            guard let requestID = entry.requestID else { continue }
            switch await ask(PodcastCloudReconcileRequest(
                mode: .reuseRequestID, requestID: requestID, sourceHash: sourceHash, audioURL: audioURL,
                cloud: cloud)) {
            case .saved:
                try? await ledger.markSaved(id: entry.id, now: now())
                counts.reused += 1
            case .resultMissing, .resultUnusable:
                // Nothing can be reused: the next run transcribes it afresh (a documented limit).
                try? await ledger.markSaved(id: entry.id, now: now())
                counts.abandoned += 1
            case .decodeFailed:
                // Not a Cloud fault. The run's own decode fails the same way, with no Cloud call.
                continue
            default:
                return .blocked(WiltedCloudRetryBlocked(
                    reason: "A paid Cloud result for this episode could not be recovered yet, so Wilted waits."))
            }
        }
        return .proceed(counts)
    }
}
