import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

/// The retry reconcile a Cloud preparation runs under `cloud-job.lock`, before it reserves spend.
extension WiltedMacModel {
    /// Reconciles the episode's earlier Cloud jobs, or throws `WiltedCloudRetryBlocked` when one
    /// is not settled and could not be confirmed. A run with nothing earlier to settle does no
    /// Cloud call. The after-Quit helper passes its own `pipeline`. `reconciler` is a test seam; production builds one from the real pipeline
    /// and `gcloud`.
    func reconcileBeforeCloudRetry(
        policy: PodcastPreparationPolicySnapshot, episode: WiltedMacEpisode,
        pipeline: PodcastPreparationPipeline? = nil, reconciler injected: WiltedCloudRetryReconciler? = nil
    ) async throws {
        guard let cloud = policy.cloudTranscription else { return }
        let download = try? await store?.download(for: ItemID(rawValue: episode.id))
        let reconciler: WiltedCloudRetryReconciler
        if let injected {
            reconciler = injected
        } else if let pipeline = pipeline ?? podcastPreparationPipeline {
            reconciler = WiltedCloudRetryReconciler(
                directory: libraryURL.deletingLastPathComponent(), configURL: cloudTranscriptionConfigURL,
                gcloud: WiltedGcloudProcess.runner(), ask: { await pipeline.askCloudWorker($0) }, cloud: cloud)
        } else {
            return
        }
        let outcome = await reconciler.reconcile(
            episodeID: episode.id, sourceHash: download?.contentHash, audioURL: download?.localURL,
            imageDigest: policy.cloudTranscription?.imageDigest)
        if case let .blocked(blocked) = outcome { throw blocked }
    }
}
#endif
