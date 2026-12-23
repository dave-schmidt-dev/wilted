import Foundation

/// Resolves the Python worker and runtime source used by podcast preparation.
public struct PodcastPipelineSourceLocations: Sendable, Equatable {
    public let workerURL: URL
    public let sourceRootURL: URL

    public init(workerURL: URL, sourceRootURL: URL) {
        self.workerURL = workerURL
        self.sourceRootURL = sourceRootURL
    }
}

/// Finds the worker package shipped in the app, with a checkout fallback for development.
public enum PodcastPipelineSourceResolver {
    public enum BundleState: Equatable, Sendable {
        case bothBundled
        case mixed
        case neitherBundled
    }

    /// Relative paths under `WiltedWorker` that a complete staged bundle
    /// contains; mirrors the staging script's `worker_sources` inventory.
    public static let requiredBundleFiles: [String] = [
        "Workers/wilted_pipeline.py",
        "Workers/wilted_worker/__init__.py",
        "Workers/wilted_worker/cloud_find_execution.py",
        "Workers/wilted_worker/cloud_prepare.py",
        "Workers/wilted_worker/cloud_prepare_state.py",
        "Workers/wilted_worker/cloud_reuse.py",
        "Workers/wilted_worker/cloud_transcript.py",
        "Workers/wilted_worker/cohere_timing.py",
        "Workers/wilted_worker/constants.py",
        "Workers/wilted_worker/cue_timing.py",
        "Workers/wilted_worker/cut_support.py",
        "Workers/wilted_worker/glossary.py",
        "Workers/wilted_worker/gpu_admission.py",
        "Workers/wilted_worker/labelled_outcome.py",
        "Workers/wilted_worker/labeller_cues.py",
        "Workers/wilted_worker/loudness.py",
        "Workers/wilted_worker/microgap_reconcile.py",
        "Workers/wilted_worker/microgap_refill.py",
        "Workers/wilted_worker/render_graph.py",
        "Workers/wilted_worker/reporting.py",
        "Workers/wilted_worker/silence_trim.py",
        "Workers/wilted_worker/stt_refill.py",
        "Workers/wilted_worker/transcript_correction.py",
        "Workers/wilted_worker/transcript_sources.py",
        "Workers/wilted_worker/transcript_summary.py",
        "src/wilted/__init__.py",
        "src/wilted/ads.py",
        "src/wilted/article_voice.py",
        "src/wilted/execution_capability.py",
        "src/wilted/gguf_repair.py",
        "src/wilted/gguf_summary.py",
        "src/wilted/llm.py",
        "src/wilted/speech_daemon_calls.py",
        "src/wilted/transcribe.py",
    ]

    /// Returns the required bundle files that are absent from `resourcesURL`'s
    /// `WiltedWorker` tree. A nil resources URL has no bundle to check.
    public static func missingBundleFiles(
        resourcesURL: URL?,
        fileManager: FileManager = .default
    ) -> [String] {
        guard let resourcesURL else { return [] }
        let bundleRoot = resourcesURL.appending(path: "WiltedWorker", directoryHint: .isDirectory)
        return requiredBundleFiles.filter { relativePath in
            let url = bundleRoot.appending(path: relativePath)
            var isDirectory = ObjCBool(false)
            let exists = fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
            return !exists || isDirectory.boolValue
        }
    }

    /// Resolves worker and source paths independently so either can be overridden.
    /// An existing `WiltedWorker` directory is authoritative even when incomplete.
    public static func resolve(
        resourcesURL: URL?,
        homeDirectoryURL: URL,
        workerOverride: URL? = nil,
        sourceRootOverride: URL? = nil,
        fileManager: FileManager = .default
    ) -> PodcastPipelineSourceLocations {
        let checkout = homeDirectoryURL.appending(
            path: "Developer/Projects/wilted/Producer", directoryHint: .isDirectory
        )
        let bundleRoot = resourcesURL?.appending(path: "WiltedWorker", directoryHint: .isDirectory)
        let bundleExists: Bool = {
            guard let bundleRoot else { return false }
            var isDirectory = ObjCBool(false)
            return fileManager.fileExists(atPath: bundleRoot.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }()

        let defaultWorker: URL
        let defaultSourceRoot: URL
        if bundleExists, let bundleRoot {
            defaultWorker = bundleRoot.appending(path: "Workers/wilted_pipeline.py")
            defaultSourceRoot = bundleRoot.appending(path: "src", directoryHint: .isDirectory)
        } else {
            defaultWorker = checkout.appending(path: "Workers/wilted_pipeline.py")
            defaultSourceRoot = checkout.appending(path: "Runtime/src", directoryHint: .isDirectory)
        }

        return PodcastPipelineSourceLocations(
            workerURL: workerOverride ?? defaultWorker,
            sourceRootURL: sourceRootOverride ?? defaultSourceRoot
        )
    }

    /// Describes whether selected paths both come from this bundle, only one does, or neither does.
    public static func bundleState(
        workerURL: URL,
        sourceRootURL: URL?,
        resourcesURL: URL?
    ) -> BundleState {
        guard let resourcesURL else { return .neitherBundled }
        let bundleRoot = resourcesURL.appending(path: "WiltedWorker", directoryHint: .isDirectory)
        let bundledWorker = bundleRoot.appending(path: "Workers/wilted_pipeline.py")
        let bundledSources = bundleRoot.appending(path: "src", directoryHint: .isDirectory)
        let workerIsBundled = workerURL.standardizedFileURL == bundledWorker.standardizedFileURL
        let sourceIsBundled = sourceRootURL.map {
            $0.standardizedFileURL == bundledSources.standardizedFileURL
        } ?? false
        if workerIsBundled && sourceIsBundled { return .bothBundled }
        if workerIsBundled || sourceIsBundled { return .mixed }
        return .neitherBundled
    }
}
