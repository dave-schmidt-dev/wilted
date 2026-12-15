import Darwin
import Foundation
import Observation
import WiltedProducer

/// Inventories tools and model files that Wilted can use, and manages its own
/// pinned Parakeet copy under Application Support.
@MainActor
@Observable
final class WiltedManagedAssets {
    struct Row: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let detail: String
        let status: String
        let bytes: Int64?
        let progress: Double?
        let canDownload: Bool
        let canCancel: Bool
        let canRemove: Bool
    }

    nonisolated static let parakeetID = "parakeet-transcription"
    nonisolated static let parakeetDirectoryName = "parakeet-tdt-0.6b-v3-bf16"
    nonisolated static let parakeetRevision = "5668bb2ddf29647ad38cecda5f09371a306381e5"

    nonisolated static let cohereID = "cohere-transcription"
    nonisolated static let cohereRowTitle = "Cohere 2B Q4 transcription model"
    nonisolated static let cohereModelID = PodcastTranscriptionModel.cohere2BQ4ModelID
    nonisolated static let cohereRevision = PodcastTranscriptionModel.cohere2BQ4Revision

    private(set) var rows: [Row] = []
    var cohereInventoryState: CohereInventoryState = .checking
    private(set) var isParakeetDownloading = false
    var parakeetLastFailure: String?
    var downloadedBytes: Int64 = 0
    var statusOverride: String?

    @ObservationIgnored let paths: WiltedManagedAssetPaths
    @ObservationIgnored let artifacts: [WiltedManagedAssetArtifact]
    @ObservationIgnored private let transfer: any WiltedManagedAssetTransferring
    @ObservationIgnored private let daemonStatusReader: SpeechDaemonStatusReader
    @ObservationIgnored var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var isManaging = false
    @ObservationIgnored private var refreshGeneration: UInt64 = 0

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        let inheritedToolPaths = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        // One order with the worker: bundled Helpers, inherited PATH, then override or Homebrew.
        let toolPaths = MediaToolResolver(bundleURL: Bundle.main.bundleURL, environment: environment)
            .toolDirectories(inheritedPATH: inheritedToolPaths)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let xdgCache = environment["XDG_CACHE_HOME"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appending(path: ".cache", directoryHint: .isDirectory)
        let huggingFaceHome = environment["HF_HOME"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? xdgCache.appending(path: "huggingface", directoryHint: .isDirectory)
        let hub = URL(fileURLWithPath: environment["HF_HUB_CACHE"]
            ?? environment["HUGGINGFACE_HUB_CACHE"]
            ?? huggingFaceHome.appending(path: "hub", directoryHint: .isDirectory).path,
            isDirectory: true)
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? home.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL.appending(path: "Contents/Resources")

        paths = WiltedManagedAssetPaths(
            home: home,
            applicationSupport: applicationSupport,
            resources: resources,
            toolDirectories: toolPaths,
            huggingFaceHub: hub,
            speechGPUCohortLock: SpeechDaemonEndpoint.socketURL(home: home, environment: environment)
                .deletingLastPathComponent().appending(path: "gpu.lock"),
            pythonOverride: environment["WILTED_PIPELINE_PYTHON"].map { URL(fileURLWithPath: $0) },
            workerOverride: environment["WILTED_PIPELINE_WORKER"].map { URL(fileURLWithPath: $0) },
            pythonPathOverride: environment["WILTED_PIPELINE_PYTHONPATH"].map { URL(fileURLWithPath: $0) },
            localModelsDirectoryOverride: environment["LOCAL_MODELS_DIR"].flatMap { configuredRoot in
                guard !configuredRoot.isEmpty else { return nil }
                return URL(fileURLWithPath: NSString(string: configuredRoot).expandingTildeInPath, isDirectory: true)
            },
            environment: environment
        )
        artifacts = Self.pinnedArtifacts
        transfer = URLSessionWiltedAssetTransfer()
        // A unit-test host must never read the live daemon.
        if WiltedMacModel.hostsTests {
            daemonStatusReader = { _ in throw DaemonUnreachableError() }
        } else {
            daemonStatusReader = Self.defaultDaemonStatusReader
        }
        rows = Self.initialRows
    }

    /// Internal seams keep filesystem, transfer, and daemon-capabilities behavior fixture-testable.
    init(
        paths: WiltedManagedAssetPaths,
        artifacts: [WiltedManagedAssetArtifact] = WiltedManagedAssets.pinnedArtifacts,
        transfer: any WiltedManagedAssetTransferring,
        daemonStatusReader: @escaping SpeechDaemonStatusReader = { _ in
            throw DaemonUnreachableError()
        }
    ) {
        self.paths = paths
        self.artifacts = artifacts
        self.transfer = transfer
        self.daemonStatusReader = daemonStatusReader
        rows = Self.initialRows
    }

    deinit {
        downloadTask?.cancel()
    }

    var modelDirectory: URL {
        paths.applicationSupport
            .appending(path: "Wilted/Models", directoryHint: .isDirectory)
            .appending(path: Self.parakeetDirectoryName, directoryHint: .isDirectory)
            .appending(path: Self.parakeetRevision, directoryHint: .isDirectory)
    }

    /// Rechecks installed, shared-cache, bundled, speech-daemon, and developer-tool paths.
    ///
    func refresh() async {
        _ = await probeAndPublish()
    }

    /// Rechecks like `refresh()` and returns the Cohere state this call read, but only while
    /// that read is still the latest probe. A newer Check again that finished (or will publish)
    /// after this one owns the state, so a superseded read returns nil and authorizes nothing.
    func refreshCohereForSelection() async -> CohereInventoryState? {
        await probeAndPublish()
    }

    private func probeAndPublish() async -> CohereInventoryState? {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let paths = self.paths
        let artifacts = self.artifacts
        let daemonStatusReader = self.daemonStatusReader
        let (inventory, cohereState) = await Task.detached(priority: .utility) {
            let cohere = Self.probeCohereInventory(paths: paths, daemonStatusReader: daemonStatusReader)
            return (Self.makeInventory(paths: paths, artifacts: artifacts, cohereState: cohere), cohere)
        }.value
        guard generation == refreshGeneration else { return nil }
        cohereInventoryState = cohereState
        let isDownloading = downloadTask != nil
        let notice = statusOverride
        // A terminal notice stays visible for the refresh that follows its
        // action. The next refresh publishes the inventory again.
        if !isDownloading { statusOverride = nil }
        if let parakeetRow = inventory.first(where: { $0.id == Self.parakeetID }),
           parakeetRow.status == "Installed for Wilted" || parakeetRow.status == "Available in shared Hugging Face cache" {
            parakeetLastFailure = nil
        }
        rows = Self.applyingDownloadState(
            inventory,
            artifacts: artifacts,
            downloadedBytes: downloadedBytes,
            isDownloading: isDownloading,
            statusOverride: notice
        )
        return cohereState
    }

    /// Copies a verified cached snapshot when present, or downloads Parakeet's pinned
    /// upstream files. The result is published only after both hashes match.
    func download(_ id: String) async {
        guard id == Self.parakeetID, downloadTask == nil, !isManaging else { return }
        guard Self.lstatType(modelDirectory) == 0 else {
            let warning = "An unverified Wilted model folder already exists. It was kept for safety."
            statusOverride = warning
            parakeetLastFailure = warning
            await refresh()
            return
        }
        parakeetLastFailure = nil
        isParakeetDownloading = true
        downloadTask = Task { [weak self] in
            await self?.performDownload()
        }
        downloadedBytes = 0
        statusOverride = nil
        await refresh()
        await downloadTask?.value
        downloadTask = nil
        isParakeetDownloading = false
        downloadedBytes = 0
        await refresh()
    }

    /// Cancels a running transfer. The incomplete staging directory is removed.
    func cancel(_ id: String) {
        guard id == Self.parakeetID else { return }
        downloadTask?.cancel()
    }

    /// Removes only the exact Wilted-owned revision. A shared speech inference
    /// lock prevents deleting it while any local GPU job may be using the files.
    func remove(_ id: String) async {
        guard id == Self.parakeetID, downloadTask == nil, !isManaging else { return }
        isManaging = true
        defer { isManaging = false }
        var locks: [WiltedManagedAssetLock] = []
        defer { withExtendedLifetime(locks) {} }

        do {
            try Self.ensureManagedParent(paths: paths)
            let assetLock = try WiltedManagedAssetLock.acquire(
                paths.applicationSupport.appending(path: "Wilted/Models/.asset-management.lock")
            )
            locks.append(assetLock)
            guard Self.hasValidManagedManifest(at: modelDirectory, expectedArtifacts: artifacts) else {
                statusOverride = "This folder is not a verified Wilted download, so it was kept."
                locks.removeAll()
                await refresh()
                return
            }
            if Self.lstatType(paths.speechGPUCohortLock) != 0 {
                do {
                    locks.append(try WiltedManagedAssetLock.acquire(
                        paths.speechGPUCohortLock,
                        createIfMissing: false
                    ))
                } catch WiltedManagedAssetLock.Error.inUse {
                    throw WiltedManagedAssetLock.Error.inUse
                } catch {
                    statusOverride = "Wilted could not check the speech processing lock, so it kept the model. Try again."
                    locks.removeAll()
                    await refresh()
                    return
                }
            }
            try Self.removeOwnedInstallation(at: modelDirectory, expectedArtifacts: artifacts)
            statusOverride = nil
        } catch WiltedManagedAssetLock.Error.inUse {
            statusOverride = "Wait for current speech processing to finish before removing this model."
        } catch {
            statusOverride = "Wilted kept the model because it could not safely verify the download."
        }
        locks.removeAll()
        await refresh()
    }

    // MARK: - Download

    private func performDownload() async {
        var assetLock: WiltedManagedAssetLock?
        defer { withExtendedLifetime(assetLock) {} }
        do {
            try Task.checkCancellation()
            try Self.ensureManagedParent(paths: paths)
            let modelsRoot = paths.applicationSupport.appending(path: "Wilted/Models", directoryHint: .isDirectory)
            assetLock = try WiltedManagedAssetLock.acquire(modelsRoot.appending(path: ".asset-management.lock"))
            guard Self.lstatType(modelDirectory) == 0 else {
                statusOverride = "A Wilted model folder already exists. It was kept for safety."
                return
            }
            let staging = modelsRoot.appending(
                path: ".\(Self.parakeetDirectoryName)-\(Self.parakeetRevision).partial",
                directoryHint: .isDirectory
            )
            if try Self.prepareStagingDirectory(staging, destination: modelDirectory, artifacts: artifacts) {
                statusOverride = nil
                return
            }
            do {
                try Self.writeStagingMarker(in: staging)
                let cachedSnapshot = Self.sharedCacheSnapshot(paths: paths)
                let total = artifacts.reduce(Int64(0)) { $0 + $1.byteCount }
                for artifact in artifacts {
                    try Task.checkCancellation()
                    let destination = staging.appending(path: artifact.filename)
                    let source = cachedSnapshot.flatMap { Self.sharedCacheFile($0, artifact: artifact, paths: paths) }
                    let base = downloadedBytes
                    let report: @MainActor @Sendable (Int64) -> Void = { [weak self] current in
                        guard let self else { return }
                        self.downloadedBytes = base + current
                        self.updateProgressRow(artifacts: artifacts)
                    }
                    let receipt: WiltedManagedAssetTransferReceipt
                    if let source {
                        var cachedReceipt: WiltedManagedAssetTransferReceipt?
                        do {
                            let cached = try await transfer.transfer(artifact, from: source, to: destination, progress: report)
                            guard cached.byteCount == artifact.byteCount, cached.sha256 == artifact.sha256 else {
                                throw WiltedManagedAssetError.integrity(artifact.filename)
                            }
                            cachedReceipt = cached
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch let error as WiltedManagedAssetError {
                            switch error {
                            case .integrity(_), .size:
                                cachedReceipt = nil
                            default:
                                // A source that vanished or became unreadable
                                // between lookup and copy is safe to fetch again.
                                guard Self.sharedCacheSourceIsUnavailable(source) else { throw error }
                                cachedReceipt = nil
                            }
                        } catch {
                            guard Self.sharedCacheSourceIsUnavailable(source) else { throw error }
                            cachedReceipt = nil
                        }
                        if let cachedReceipt {
                            receipt = cachedReceipt
                        } else {
                            try Self.removeStagedArtifact(destination)
                            statusOverride = "Shared cached copy failed verification. Downloading a fresh pinned copy."
                            updateProgressRow(artifacts: artifacts)
                            receipt = try await transfer.transfer(artifact, from: nil, to: destination, progress: report)
                            guard receipt.byteCount == artifact.byteCount, receipt.sha256 == artifact.sha256 else {
                                throw WiltedManagedAssetError.integrity(artifact.filename)
                            }
                            statusOverride = nil
                        }
                    } else {
                        receipt = try await transfer.transfer(artifact, from: nil, to: destination, progress: report)
                    }
                    guard receipt.byteCount == artifact.byteCount,
                          receipt.sha256 == artifact.sha256 else {
                        throw WiltedManagedAssetError.integrity(artifact.filename)
                    }
                    downloadedBytes = base + receipt.byteCount
                    guard downloadedBytes <= total else { throw WiltedManagedAssetError.size }
                }
                try Task.checkCancellation()
                try Self.writeManifest(in: staging, artifacts: artifacts)
                guard Self.isOwnedInstallation(at: staging, expectedArtifacts: artifacts) else {
                    throw WiltedManagedAssetError.installationVerification
                }
                try Self.publish(staging: staging, to: modelDirectory)
                statusOverride = nil
                parakeetLastFailure = nil
            } catch {
                if Self.hasValidStagingMarker(staging) {
                    try? Self.removeTreeWithoutFollowingLinks(staging)
                }
                throw error
            }
        } catch is CancellationError {
            statusOverride = "Download cancelled. Wilted removed the incomplete files."
            parakeetLastFailure = nil
        } catch WiltedManagedAssetError.integrity(let filename) {
            let message = "Wilted removed the incomplete download because \(filename) failed its SHA-256 check."
            statusOverride = message
            parakeetLastFailure = message
        } catch WiltedManagedAssetError.unsafePath {
            let message = "Wilted kept a protected download folder for safety."
            statusOverride = message
            parakeetLastFailure = message
        } catch WiltedManagedAssetLock.Error.inUse {
            let message = "Another Wilted window is already managing model files."
            statusOverride = message
            parakeetLastFailure = message
        } catch {
            let message = "Download failed. Check the connection and free disk space, then try again."
            statusOverride = message
            parakeetLastFailure = message
        }
    }

    /// Confirms that a shared-cache file can still be opened for copying. Used
    /// only to decide whether a failed source copy may fall back to the pinned
    /// remote file.
    private nonisolated static func sharedCacheSourceIsUnavailable(_ source: URL) -> Bool {
        guard lstatType(source) == S_IFREG else { return true }
        let descriptor = Darwin.open(fileSystemPath(source), O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return true }
        Darwin.close(descriptor)
        return false
    }

    private func updateProgressRow(artifacts: [WiltedManagedAssetArtifact]) {
        let total = artifacts.reduce(Int64(0)) { $0 + $1.byteCount }
        guard let index = rows.firstIndex(where: { $0.id == Self.parakeetID }) else { return }
        let old = rows[index]
        rows[index] = Row(
            id: old.id, title: old.title,
            detail: "\(Self.formattedSize(total)) · pinned 16-bit BF16 model",
            status: statusOverride ?? "Downloading · \(Self.formattedSize(downloadedBytes)) of \(Self.formattedSize(total))",
            bytes: downloadedBytes,
            progress: total > 0 ? min(1, Double(downloadedBytes) / Double(total)) : nil,
            canDownload: false, canCancel: true, canRemove: false
        )
    }
}
