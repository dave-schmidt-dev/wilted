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
            path: "Documents/Projects/wilted/Producer", directoryHint: .isDirectory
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
