import Foundation
import WiltedProducer

extension WiltedManagedAssets {
    // MARK: - Inventory

    nonisolated static var initialRows: [Row] {
        [
            Row(id: "python-worker", title: "Speech helper", detail: "Python and Wilted's local audio worker",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "speech-service", title: "Speech service", detail: "Shared local inference service",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "ffmpeg", title: "FFmpeg", detail: "Audio conversion and silence detection",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "ffprobe", title: "FFprobe", detail: "Audio duration and stream inspection",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: Self.parakeetID, title: "Parakeet transcription model", detail: "16-bit BF16 · CC BY 4.0",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "kokoro-tts", title: "Speech narration model", detail: "Kokoro 82M · shared speech service",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "gemma-transcript-summary", title: "Transcript summary model", detail: "Gemma 4 E4B · repaired GGUF",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "chatterbox-runtime", title: "Article narration runtime", detail: "Python and Wilted's local voice worker",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "chatterbox-narration", title: "Article narration model", detail: "Chatterbox Turbo · local voice synthesis",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "chatterbox-voices", title: "Narration voice samples", detail: "Local reference audio used by Chatterbox",
                status: "Checking…", bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
        ]
    }

    nonisolated static var pinnedArtifacts: [WiltedManagedAssetArtifact] {
        let prefix = "https://huggingface.co/rahulsharmavishwakarma/vesper-parakeet-tdt-0.6b-v3-mlx-bf16/resolve/\(parakeetRevision)/"
        return [
            WiltedManagedAssetArtifact(
                filename: "config.json", byteCount: 244_093,
                sha256: "f320f1292511f34ec47f513755fe20fd01dbfc09a925d42730e66059a6e1ef4c",
                remoteURL: URL(string: prefix + "config.json")!
            ),
            WiltedManagedAssetArtifact(
                filename: "model.safetensors", byteCount: 1_254_184_375,
                sha256: "77f8ac63bc6df3cf31cff8c6a1ea045c8c964de5ccee257fd54152cd9eaa091b",
                remoteURL: URL(string: prefix + "model.safetensors")!
            ),
        ]
    }

    nonisolated static func makeInventory(paths: WiltedManagedAssetPaths, artifacts: [WiltedManagedAssetArtifact]) -> [Row] {
        let revision = parakeetRevision
        let owned = paths.applicationSupport
            .appending(path: "Wilted/Models/\(parakeetDirectoryName)/\(revision)", directoryHint: .isDirectory)
        let cacheSnapshot = sharedCacheSnapshot(paths: paths)
        let runtime = paths.home.appending(path: "Documents/Projects/wilted/Producer/Runtime", directoryHint: .isDirectory)
        let python = paths.pythonOverride ?? runtime.appending(path: ".venv/bin/python")
        let sources = PodcastPipelineSourceResolver.resolve(
            resourcesURL: paths.resources,
            homeDirectoryURL: paths.home,
            workerOverride: paths.workerOverride,
            sourceRootOverride: paths.pythonPathOverride
        )
        let requiredSource = sources.sourceRootURL.appending(path: "wilted/execution_capability.py")
        let pythonReady = isExecutableFile(python)
        let workerReady = isRegularFileFollowingSymlinks(sources.workerURL)
        let sourceReady = isRegularFileFollowingSymlinks(requiredSource)
        let bundleState = PodcastPipelineSourceResolver.bundleState(
            workerURL: sources.workerURL,
            sourceRootURL: sources.sourceRootURL,
            resourcesURL: paths.resources
        )
        let bundleComplete = PodcastPipelineSourceResolver.missingBundleFiles(
            resourcesURL: paths.resources
        ).isEmpty
        let pythonStatus: String
        if bundleState == .bothBundled {
            if workerReady, sourceReady, bundleComplete {
                pythonStatus = pythonReady ? "Bundled worker · external Python found" : "Bundled worker · Python missing"
            } else {
                pythonStatus = "Incomplete configuration"
            }
        } else {
            pythonStatus = pythonReady && workerReady && sourceReady
                ? "Ready in a shared installation"
                : "Incomplete configuration"
        }

        let socket = paths.home.appending(path: "Documents/Projects/speech-stack/.state/speechd.sock")
        let speechServiceAvailable = isSocket(socket)

        let ffmpeg = findTool("ffmpeg", paths: paths)
        let ffprobe = findTool("ffprobe", paths: paths)
        let ownedParentIsSafe = pathHasNoSymlinkComponents(owned.deletingLastPathComponent())
        let ownedExists = lstatType(owned) != 0 || !ownedParentIsSafe
        let managed = isOwnedInstallation(at: owned, expectedArtifacts: artifacts)
        let managedManifest = hasValidManagedManifest(at: owned, expectedArtifacts: artifacts)
        let removable = canSafelyRemoveOwnedInstallation(at: owned, expectedArtifacts: artifacts)
        let cacheFiles = cacheSnapshot.map { snapshot in
            artifacts.allSatisfy { sharedCacheFile(snapshot, artifact: $0, paths: paths) != nil }
        } ?? false
        let installedModelBytes = managedManifest ? directoryBytes(owned) : nil
        let modelStatus: String
        let modelDetail: String
        if managed {
            modelStatus = "Installed for Wilted"
            modelDetail = "16-bit BF16 · \(formattedSize(installedModelBytes ?? 0)) · CC BY 4.0"
        } else if managedManifest && removable {
            modelStatus = "Incomplete Wilted model · safe to remove"
            modelDetail = "Wilted's install record is valid, but one or more model files are missing or incomplete."
        } else if ownedExists {
            modelStatus = "Unverified Wilted folder · kept for safety"
            modelDetail = "This folder does not match Wilted's verified model manifest."
        } else if cacheFiles {
            modelStatus = "Available in shared Hugging Face cache"
            modelDetail = "\(formattedSize(artifacts.reduce(0) { $0 + $1.byteCount }) ) · read-only source; Wilted can verify and copy it."
        } else {
            modelStatus = "Not downloaded"
            modelDetail = "\(formattedSize(artifacts.reduce(0) { $0 + $1.byteCount })) download · 16-bit BF16 · CC BY 4.0"
        }
        let modelRow = Row(
            id: parakeetID, title: "Parakeet transcription model",
            detail: modelDetail, status: modelStatus, bytes: installedModelBytes,
            progress: nil, canDownload: !managed && !ownedExists,
            canCancel: false, canRemove: removable
        )

        let chatterbox = paths.home.appending(path: "Documents/Projects/chatterbox/models/chatterbox-turbo-8bit", directoryHint: .isDirectory)
        let voiceSamples = paths.home.appending(path: "Documents/Projects/chatterbox/reference-audio/prepared", directoryHint: .isDirectory)
        let chatterboxPresent = isDirectory(chatterbox)
        let voiceSamplesPresent = isDirectory(voiceSamples)
        let narrationPython = paths.home.appending(path: ".venvs/speech/bin/python")
        let narrationHelpers = [
            paths.resources.appending(path: "article_voice.py"),
            paths.home.appending(path: "Documents/Projects/wilted/Producer/Runtime/src/wilted/article_voice.py"),
        ]
        let narrationWorker = paths.home.appending(path: "Documents/Projects/wilted/Producer/Workers/wilted_worker")
        let narrationWorkerFiles = ["__init__.py", "gpu_admission.py", "reporting.py", "constants.py"]
        let narrationRuntimeReady = isExecutableFile(narrationPython)
            && narrationHelpers.contains(where: { isRegularFileFollowingSymlinks($0) })
            && narrationWorkerFiles.allSatisfy {
                isRegularFileFollowingSymlinks(narrationWorker.appending(path: $0))
            }
            && ffmpeg != nil
        let narrationRuntimeRow = Row(
            id: "chatterbox-runtime", title: "Article narration runtime",
            detail: "Chatterbox Python, Wilted voice worker, and FFmpeg",
            status: narrationRuntimeReady ? "Ready in a shared installation" : "Incomplete configuration",
            bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false
        )
        let narrationRow = Row(
            id: "chatterbox-narration", title: "Article narration model",
            detail: "Chatterbox Turbo · external article narration",
            status: chatterboxPresent ? "Folder found in a shared installation" : "Not found",
            bytes: chatterboxPresent ? directoryBytes(chatterbox) : nil,
            progress: nil, canDownload: false, canCancel: false, canRemove: false
        )
        let voiceRow = Row(
            id: "chatterbox-voices", title: "Narration voice samples",
            detail: "Local reference audio used by Chatterbox",
            status: voiceSamplesPresent ? "Folder found in a shared installation" : "Not found",
            bytes: voiceSamplesPresent ? directoryBytes(voiceSamples) : nil,
            progress: nil, canDownload: false, canCancel: false, canRemove: false
        )

        let kokoroRoot = paths.huggingFaceHub.appending(
            path: "models--mlx-community--Kokoro-82M-bf16", directoryHint: .isDirectory
        )
        let kokoroPresent = hasHuggingFaceSnapshot(
            modelRoot: kokoroRoot,
            requiredFiles: ["config.json", "model.safetensors"],
            cacheRoot: paths.huggingFaceHub
        )
        let kokoroBytes = directoryBytes(kokoroRoot.appending(path: "blobs", directoryHint: .isDirectory))
        let kokoroRow = Row(
            id: "kokoro-tts", title: "Speech narration model",
            detail: "Kokoro 82M · shared speech service · Hugging Face cache is read-only",
            status: kokoroPresent ? "Model files found in shared Hugging Face cache" : "Not found in this cache",
            bytes: kokoroPresent ? kokoroBytes : nil,
            progress: nil, canDownload: false, canCancel: false, canRemove: false
        )

        let localModelsRoot = paths.localModelsDirectoryOverride
            ?? paths.home.appending(path: "models", directoryHint: .isDirectory)
        let gguf = localModelsRoot.appending(
            path: "gemma-4-repaired/gemma-4-E4B_q4_0-it-2026-07-15-repaired.gguf"
        )
        let ggufBytes = externalFileSize(gguf)
        let ggufRow = Row(
            id: "gemma-transcript-summary", title: "Transcript summary model",
            detail: "Repaired Gemma 4 E4B GGUF · local model store is read-only",
            status: ggufBytes == nil ? "Not found" : "Available in local model store",
            bytes: ggufBytes, progress: nil, canDownload: false, canCancel: false, canRemove: false
        )

        return [
            Row(id: "python-worker", title: "Speech helper", detail: "Python and Wilted's local audio worker",
                status: pythonStatus, bytes: nil,
                progress: nil, canDownload: false, canCancel: false, canRemove: false),
            Row(id: "speech-service", title: "Speech service", detail: "Shared local inference service",
                status: speechServiceAvailable ? "Available in a shared installation" : "Not found",
                bytes: nil, progress: nil, canDownload: false, canCancel: false, canRemove: false),
            toolRow(id: "ffmpeg", title: "FFmpeg", detail: "Audio conversion and silence detection", tool: ffmpeg),
            toolRow(id: "ffprobe", title: "FFprobe", detail: "Audio duration and stream inspection", tool: ffprobe),
            modelRow,
            kokoroRow,
            ggufRow,
            narrationRuntimeRow,
            narrationRow,
            voiceRow,
        ]
    }

    nonisolated static func applyingDownloadState(
        _ inventory: [Row],
        artifacts: [WiltedManagedAssetArtifact],
        downloadedBytes: Int64,
        isDownloading: Bool,
        statusOverride: String?
    ) -> [Row] {
        guard let index = inventory.firstIndex(where: { $0.id == parakeetID }) else { return inventory }
        var rows = inventory
        let original = rows[index]
        let total = artifacts.reduce(Int64(0)) { $0 + $1.byteCount }
        if isDownloading {
            rows[index] = Row(
                id: original.id, title: original.title,
                detail: "\(formattedSize(total)) · pinned 16-bit BF16 model",
                status: statusOverride ?? "Downloading · \(formattedSize(downloadedBytes)) of \(formattedSize(total))",
                bytes: downloadedBytes, progress: total > 0 ? min(1, Double(downloadedBytes) / Double(total)) : nil,
                canDownload: false, canCancel: true, canRemove: false
            )
        } else if let statusOverride {
            rows[index] = Row(
                id: original.id, title: original.title, detail: original.detail, status: statusOverride,
                bytes: original.bytes, progress: nil, canDownload: original.canDownload,
                canCancel: false, canRemove: original.canRemove
            )
        }
        return rows
    }

    nonisolated static func toolRow(id: String, title: String, detail: String, tool: URL?) -> Row {
        Row(id: id, title: title, detail: detail,
            status: tool.map { _ in "Found in a shared installation" } ?? "Not found",
            bytes: tool.flatMap(externalFileSize), progress: nil,
            canDownload: false, canCancel: false, canRemove: false)
    }


}
