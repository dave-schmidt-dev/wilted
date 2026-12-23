import Foundation
import os

#if canImport(WiltedProducer)
import WiltedProducer

extension WiltedMacModel {
    nonisolated static let cloudReconcileLog = Logger(subsystem: "com.zerodelta.wilted.mac", category: "CloudReconcile")

    /// How long Quit lets a cancelled Cloud run write its window record. A
    /// Cloud wait never holds the quit past this.
    static let cloudQuitSettleBudget: Duration = .milliseconds(1_500)

    /// Records the execution a running Cloud preparation belongs to, from the
    /// worker's progress, so a relaunch can find it. Other stages are ignored.
    func observeCloudProgress(_ progress: PodcastPreparationProgress, for episodeID: String) {
        guard progress.stage.hasPrefix("cloud."),
              let note = WiltedCloudJobNote.parse(
                stage: progress.stage, detail: progress.detail, executionName: progress.executionName,
                requestID: progress.requestID?.uuidString.lowercased()) else { return }
        let directory = libraryURL.deletingLastPathComponent()
        cloudNoteWrites.start {
            do {
                try await WiltedCloudSpendLedger(directory: directory).noteJob(
                    episodeID: episodeID, executionName: note.executionName, requestID: note.requestID,
                    sourceHash: note.sourceHash, imageDigest: note.imageDigest,
                    saved: note.saved, succeeded: note.succeeded)
            } catch {
                WiltedCloudSpendLedger.logger.error("cloud spend note failed")
            }
        }
    }

    /// Cancels every Cloud preparation now. Each worker's process group is
    /// killed with no grace (the runner does that on cancellation), and each
    /// run records its episode abandoned with the reason "quit". The wait is
    /// capped, so a Cloud run can never hold Quit; whatever is still running
    /// is cancelled by the next launch's reconciliation.
    func cancelCloudPreparationsForTermination() async {
        // Quit stops local watching, never a Google run.
        await stopCloudPreparationLifecycle()
        // Prepare jobs run in their own detached `cloud-start` process and are
        // tracked outside this kill list, so Quit leaves them alone.
        let tasks = cloudPreparationEpisodes.compactMap { podcastPreparationTasks[$0] }
        guard !tasks.isEmpty || cloudNoteWrites.pendingCount > 0 else { return }
        let deadline = ContinuousClock.now + Self.cloudQuitSettleBudget
        if !tasks.isEmpty {
            // Only Quit kills a Cloud worker without grace; a plain Cancel lets it
            // cancel its execution itself.
            SubprocessPodcastPipelineRunner.setAppTerminating(true)
            for task in tasks { task.cancel() }
            while ContinuousClock.now < deadline,
                  cloudPreparationEpisodes.contains(where: { podcastPreparationTasks[$0] != nil }) {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        // The execution notes the run wrote just before Quit are what the next
        // launch cancels by name, so they finish inside the same budget.
        await cloudNoteWrites.settle(until: deadline)
    }

    /// Settles what a previous launch left running in Google Cloud. It runs off
    /// the main actor after the store is ready, is bounded, and never blocks
    /// launch. Reservations of runs that are live now are left alone.
    func startCloudReconciliation(runner: WiltedGcloudRunner? = nil) {
        let directory = libraryURL.deletingLastPathComponent()
        guard !fixtureMode, !isClosingTemporaryState,
              FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(WiltedCloudSpendLedger.fileName).path) else { return }
        var live = Set(podcastPreparationTasks.keys)
        if case let .active(run)? = backgroundSession?.activeRunState(), let id = run.episodeID { live.insert(id) }
        let reconciler = WiltedCloudReconciler(
            directory: directory, configURL: cloudTranscriptionConfigURL,
            runner: runner ?? WiltedGcloudProcess.runner(), reservedBefore: Date(), liveEpisodeIDs: live,
            status: { Self.cloudReconcileLog.notice("\($0, privacy: .public)") }
        )
        Task.detached(priority: .utility) {
            // The same lock every Cloud job holds, so a settlement never races a retry's reconcile
            // or another process's job. A busy lock means a job is running: the pass waits for
            // the next launch.
            guard let lock = try? await WiltedCloudJobLock.acquire(directory: directory) else { return }
            defer { lock.release() }
            await reconciler.reconcile()
        }
    }
}
#endif
