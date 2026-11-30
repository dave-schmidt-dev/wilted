import CryptoKit
import Darwin
import Foundation
import WiltedProducer
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedManagedAssetsTests: XCTestCase {
    private struct Rig {
        let root: URL
        let paths: WiltedManagedAssetPaths
        let artifacts: [WiltedManagedAssetArtifact]
        let contents: [String: Data]
        let manager: WiltedManagedAssets
        let attempts: TransferAttempts
    }

    private struct FixtureTransfer: WiltedManagedAssetTransferring {
        let contents: [String: Data]
        let gate: TransferGate?
        let attempts: TransferAttempts
        var beforeCopy: (@Sendable (URL?) throws -> Void)? = nil

        func transfer(
            _ artifact: WiltedManagedAssetArtifact,
            from source: URL?,
            to destination: URL,
            progress: @escaping @MainActor @Sendable (Int64) -> Void
        ) async throws -> WiltedManagedAssetTransferReceipt {
            await attempts.record(isSharedCache: source != nil)
            try beforeCopy?(source)
            if let gate {
                await gate.hold()
                try Task.checkCancellation()
            }
            let data: Data
            if let source {
                data = try Data(contentsOf: source)
            } else if let fixture = contents[artifact.filename] {
                data = fixture
            } else {
                throw WiltedManagedAssetError.http
            }
            try data.write(to: destination, options: .withoutOverwriting)
            await progress(Int64(data.count))
            return WiltedManagedAssetTransferReceipt(byteCount: Int64(data.count), sha256: Self.sha256(data))
        }

        private static func sha256(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    private actor TransferAttempts {
        private var sharedCache = 0
        private var remote = 0

        func record(isSharedCache: Bool) {
            if isSharedCache { sharedCache += 1 } else { remote += 1 }
        }

        func counts() -> (sharedCache: Int, remote: Int) { (sharedCache, remote) }
    }

    private actor TransferGate {
        private var hasEntered = false
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func hold() async {
            hasEntered = true
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func isEntered() -> Bool { hasEntered }

        func waitUntilEntered() async {
            if hasEntered { return }
            for _ in 0..<100 {
                if hasEntered { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        func release() {
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    func testVerifiedModelCanBeDownloadedAndRemoved() async throws {
        let rig = makeRig()
        let id = try XCTUnwrap(rig.manager.rows.first { $0.title == "Parakeet transcription model" }?.id)
        await rig.manager.download(id)

        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(row.status, "Installed for Wilted")
        XCTAssertTrue(row.canRemove)
        for artifact in rig.artifacts {
            XCTAssertEqual(
                try Data(contentsOf: rig.manager.modelDirectory.appending(path: artifact.filename)),
                rig.contents[artifact.filename]
            )
        }

        await rig.manager.remove(row.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.manager.modelDirectory.path))
    }

    func testVerifiedSharedCacheIsCopiedWithoutMutatingItsFiles() async throws {
        let rig = makeRig()
        let (blobs, snapshot) = try installSharedCache(in: rig)

        await rig.manager.download(WiltedManagedAssets.parakeetID)

        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(row.status, "Installed for Wilted")
        for artifact in rig.artifacts {
            let blob = blobs.appending(path: "fixture-\(artifact.filename)")
            XCTAssertEqual(try Data(contentsOf: blob), rig.contents[artifact.filename])
            XCTAssertEqual(WiltedManagedAssets.lstatType(snapshot.appending(path: artifact.filename)), S_IFLNK)
        }
    }

    func testSameSizeCorruptSharedCacheFallsBackToPinnedTransfer() async throws {
        let rig = makeRig()
        let corruptModel = Data(repeating: 0xFF, count: rig.contents["model.safetensors"]!.count)
        let (blobs, _) = try installSharedCache(in: rig, overrides: ["model.safetensors": corruptModel])

        await rig.manager.download(WiltedManagedAssets.parakeetID)

        let counts = await rig.attempts.counts()
        XCTAssertEqual(counts.sharedCache, 2)
        XCTAssertEqual(counts.remote, 1)
        XCTAssertEqual(
            try Data(contentsOf: rig.manager.modelDirectory.appending(path: "model.safetensors")),
            rig.contents["model.safetensors"]
        )
        let corruptCache = blobs.appending(path: "fixture-model.safetensors")
        XCTAssertEqual(try Data(contentsOf: corruptCache), corruptModel)
    }

    func testSharedCacheSourceDisappearingBeforeCopyFallsBackSafely() async throws {
        let rig = makeRig(beforeCopy: { source in
            guard let source, source.lastPathComponent == "fixture-model.safetensors" else { return }
            try FileManager.default.removeItem(at: source)
        })
        try installSharedCache(in: rig)

        await rig.manager.download(WiltedManagedAssets.parakeetID)

        let counts = await rig.attempts.counts()
        XCTAssertEqual(counts.sharedCache, 2)
        XCTAssertEqual(counts.remote, 1)
        XCTAssertEqual(
            try Data(contentsOf: rig.manager.modelDirectory.appending(path: "model.safetensors")),
            rig.contents["model.safetensors"]
        )
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(row.status, "Installed for Wilted")
    }

    func testCachedCopyFailureWithReadableSourceDoesNotFallBack() async throws {
        let rig = makeRig(beforeCopy: { source in
            if source != nil { throw WiltedManagedAssetError.fileCreation }
        })
        try installSharedCache(in: rig)

        await rig.manager.download(WiltedManagedAssets.parakeetID)

        let counts = await rig.attempts.counts()
        XCTAssertEqual(counts.sharedCache, 1)
        XCTAssertEqual(counts.remote, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.manager.modelDirectory.path))
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertTrue(row.status.contains("Download failed"), row.status)
    }

    func testHashMismatchDoesNotPublishOrLeavePartialFiles() async throws {
        let content = Self.fixtureContents()
        let artifacts = makeArtifacts(contents: content, wrongModelDigest: true)
        let rig = makeRig(fixtureContents: content, artifacts: artifacts)

        await rig.manager.download(WiltedManagedAssets.parakeetID)

        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.manager.modelDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirectory(for: rig).path))
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertTrue(row.status.contains("model.safetensors failed its SHA-256 check"), row.status)

        await rig.manager.refresh()

        let refreshed = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(refreshed.status, "Not downloaded")
        XCTAssertTrue(refreshed.canDownload)
    }

    func testValidInstallManifestAllowsSafeRemovalOfIncompleteModel() async throws {
        let rig = makeRig()
        await rig.manager.download(WiltedManagedAssets.parakeetID)
        let missingModel = rig.manager.modelDirectory.appending(path: "model.safetensors")
        try FileManager.default.removeItem(at: missingModel)

        await rig.manager.refresh()

        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertTrue(row.canRemove)
        XCTAssertFalse(row.canDownload)
        await rig.manager.remove(row.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.manager.modelDirectory.path))
    }

    func testSymlinkPayloadIsKeptAndExternalTargetIsUntouched() async throws {
        let rig = makeRig()
        await rig.manager.download(WiltedManagedAssets.parakeetID)
        let external = rig.root.appending(path: "outside-model.bin")
        let sentinel = Data("outside data remains".utf8)
        try sentinel.write(to: external)
        let model = rig.manager.modelDirectory.appending(path: "model.safetensors")
        try FileManager.default.removeItem(at: model)
        try FileManager.default.createSymbolicLink(at: model, withDestinationURL: external)

        await rig.manager.refresh()
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertFalse(row.canRemove)
        await rig.manager.remove(row.id)

        XCTAssertEqual(try Data(contentsOf: external), sentinel)
        XCTAssertEqual(WiltedManagedAssets.lstatType(model), S_IFLNK)
    }

    func testSymlinkModelParentIsShownAsProtectedAndNeverWrittenThrough() async throws {
        let rig = makeRig()
        let modelsRoot = rig.paths.applicationSupport.appending(
            path: "Wilted/Models", directoryHint: .isDirectory
        )
        let external = rig.root.appending(path: "outside-model-store", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let foreign = external.appending(path: "owner-data.txt")
        let sentinel = Data("outside folder remains".utf8)
        try sentinel.write(to: foreign)
        try FileManager.default.createSymbolicLink(
            at: modelsRoot.appending(path: WiltedManagedAssets.parakeetDirectoryName),
            withDestinationURL: external
        )

        await rig.manager.refresh()
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertFalse(row.canDownload)
        XCTAssertFalse(row.canRemove)
        await rig.manager.download(row.id)

        XCTAssertEqual(try Data(contentsOf: foreign), sentinel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.manager.modelDirectory.appending(path: "model.safetensors").path))
    }

    func testActiveSpeechLockBlocksRemoval() async throws {
        let rig = makeRig()
        await rig.manager.download(WiltedManagedAssets.parakeetID)
        let lockURL = rig.paths.speechGPUCohortLock
        try FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, mode_t(0o600))
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { Darwin.close(fd) } }

        await rig.manager.remove(WiltedManagedAssets.parakeetID)

        XCTAssertTrue(FileManager.default.fileExists(atPath: rig.manager.modelDirectory.path))
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertTrue(row.status.contains("Wait for current speech processing"), row.status)

        await rig.manager.refresh()

        let refreshed = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(refreshed.status, "Installed for Wilted")
        XCTAssertTrue(refreshed.canRemove)
    }

    func testUnavailableSpeechLockKeepsModelAndSaysWhy() async throws {
        let rig = makeRig()
        await rig.manager.download(WiltedManagedAssets.parakeetID)
        try FileManager.default.createDirectory(
            at: rig.paths.speechGPUCohortLock, withIntermediateDirectories: true
        )

        await rig.manager.remove(WiltedManagedAssets.parakeetID)

        XCTAssertTrue(FileManager.default.fileExists(atPath: rig.manager.modelDirectory.path))
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(
            row.status,
            "Wilted could not check the speech processing lock, so it kept the model. Try again."
        )

        await rig.manager.refresh()

        let refreshed = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(refreshed.status, "Installed for Wilted")
    }

    func testCancellationRemovesMarkedStagingDirectory() async throws {
        let gate = TransferGate()
        let rig = makeRig(gate: gate)
        let id = try XCTUnwrap(rig.manager.rows.first { $0.title == "Parakeet transcription model" }?.id)
        let operation = Task { await rig.manager.download(id) }
        await gate.waitUntilEntered()
        guard await gate.isEntered() else {
            rig.manager.cancel(id)
            await gate.release()
            await operation.value
            XCTFail("Fixture transfer did not reach its gate")
            return
        }

        rig.manager.cancel(id)
        await gate.release()
        await operation.value

        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirectory(for: rig).path))
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertTrue(row.status.contains("Download cancelled"), row.status)

        await rig.manager.refresh()

        let refreshed = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(refreshed.status, "Not downloaded")
        XCTAssertTrue(refreshed.canDownload)
    }

    func testProtectedStagingDirectoryIsKeptAndReported() async throws {
        let rig = makeRig()
        let stage = stagingDirectory(for: rig)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let foreign = stage.appending(path: "owner-data.txt")
        let sentinel = Data("staging owner data".utf8)
        try sentinel.write(to: foreign)

        await rig.manager.download(WiltedManagedAssets.parakeetID)

        XCTAssertEqual(try Data(contentsOf: foreign), sentinel)
        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(row.status, "Wilted kept a protected download folder for safety.")

        await rig.manager.refresh()

        let refreshed = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(refreshed.status, "Not downloaded")
    }

    func testInitialAndRefreshedRowsKeepTheSameOrder() async throws {
        let rig = makeRig()

        await rig.manager.refresh()

        XCTAssertEqual(WiltedManagedAssets.initialRows.map(\.id), rig.manager.rows.map(\.id))
        XCTAssertEqual(WiltedManagedAssets.initialRows.map(\.title), rig.manager.rows.map(\.title))
    }

    func testUnownedFolderIsKept() async throws {
        let rig = makeRig()
        try FileManager.default.createDirectory(at: rig.manager.modelDirectory, withIntermediateDirectories: true)
        let foreign = rig.manager.modelDirectory.appending(path: "owner-data.txt")
        try Data("not Wilted's".utf8).write(to: foreign)

        await rig.manager.remove(WiltedManagedAssets.parakeetID)

        XCTAssertEqual(try Data(contentsOf: foreign), Data("not Wilted's".utf8))
    }

    func testChatterboxModelFolderDoesNotImplyItsRuntimeIsReady() async throws {
        let rig = makeRig()
        let modelFolder = rig.root.appending(
            path: "Documents/Projects/chatterbox/models/chatterbox-turbo-8bit",
            directoryHint: .isDirectory
        )
        let voiceFolder = rig.root.appending(
            path: "Documents/Projects/chatterbox/reference-audio/prepared",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: modelFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: voiceFolder, withIntermediateDirectories: true)

        await rig.manager.refresh()

        let model = try XCTUnwrap(rig.manager.rows.first { $0.id == "chatterbox-narration" })
        let runtime = try XCTUnwrap(rig.manager.rows.first { $0.id == "chatterbox-runtime" })
        XCTAssertEqual(model.status, "Folder found in a shared installation")
        XCTAssertEqual(runtime.status, "Incomplete configuration")
        XCTAssertNil(runtime.bytes)
        XCTAssertFalse(runtime.canDownload)
        XCTAssertFalse(runtime.canRemove)
    }

    func testPodcastWorkerInventoryUsesBundledSourcePackage() throws {
        let rig = makeRig()
        try stageWorkerBundle(in: rig)
        XCTAssertTrue(PodcastPipelineSourceResolver.missingBundleFiles(resourcesURL: rig.paths.resources).isEmpty)

        let pathsWithPython = { (python: URL) in
            WiltedManagedAssetPaths(
                home: rig.paths.home,
                applicationSupport: rig.paths.applicationSupport,
                resources: rig.paths.resources,
                toolDirectories: rig.paths.toolDirectories,
                huggingFaceHub: rig.paths.huggingFaceHub,
                speechGPUCohortLock: rig.paths.speechGPUCohortLock,
                pythonOverride: python,
                workerOverride: nil,
                pythonPathOverride: nil,
                localModelsDirectoryOverride: nil
            )
        }
        let paths = pathsWithPython(URL(fileURLWithPath: "/usr/bin/true"))
        let row = try XCTUnwrap(WiltedManagedAssets.makeInventory(
            paths: paths, artifacts: WiltedManagedAssets.pinnedArtifacts
        ).first { $0.id == "python-worker" })
        XCTAssertEqual(row.status, "Bundled worker · external Python found")

        let pathsWithoutPython = pathsWithPython(rig.root.appending(path: "missing-python"))
        let missingPython = try XCTUnwrap(WiltedManagedAssets.makeInventory(
            paths: pathsWithoutPython, artifacts: WiltedManagedAssets.pinnedArtifacts
        ).first { $0.id == "python-worker" })
        XCTAssertEqual(missingPython.status, "Bundled worker · Python missing")
    }

    func testPodcastWorkerBundleMissingInventoryFileIsIncomplete() throws {
        let rig = makeRig()
        try stageWorkerBundle(in: rig, excluding: "Workers/wilted_worker/constants.py")
        XCTAssertEqual(
            PodcastPipelineSourceResolver.missingBundleFiles(resourcesURL: rig.paths.resources),
            ["Workers/wilted_worker/constants.py"]
        )
        let paths = WiltedManagedAssetPaths(
            home: rig.paths.home,
            applicationSupport: rig.paths.applicationSupport,
            resources: rig.paths.resources,
            toolDirectories: rig.paths.toolDirectories,
            huggingFaceHub: rig.paths.huggingFaceHub,
            speechGPUCohortLock: rig.paths.speechGPUCohortLock,
            pythonOverride: URL(fileURLWithPath: "/usr/bin/true"),
            workerOverride: nil,
            pythonPathOverride: nil,
            localModelsDirectoryOverride: nil
        )
        let row = try XCTUnwrap(WiltedManagedAssets.makeInventory(
            paths: paths, artifacts: WiltedManagedAssets.pinnedArtifacts
        ).first { $0.id == "python-worker" })
        XCTAssertEqual(row.status, "Incomplete configuration")
    }

    func testArticleNarrationRuntimeFindsFFmpegInToolDirectories() throws {
        let rig = makeRig()
        let fileManager = FileManager.default
        func write(_ url: URL, executable: Bool) throws {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("# fixture".utf8).write(to: url)
            try fileManager.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        }
        try write(rig.root.appending(path: ".venvs/speech/bin/python"), executable: true)
        try write(rig.paths.resources.appending(path: "article_voice.py"), executable: false)
        let worker = rig.root.appending(path: "Documents/Projects/wilted/Producer/Workers/wilted_worker")
        for name in ["__init__.py", "gpu_admission.py", "reporting.py", "constants.py"] {
            try write(worker.appending(path: name), executable: false)
        }
        func runtimeStatus() throws -> String {
            try XCTUnwrap(WiltedManagedAssets.makeInventory(
                paths: rig.paths, artifacts: WiltedManagedAssets.pinnedArtifacts
            ).first { $0.id == "chatterbox-runtime" }).status
        }

        XCTAssertEqual(try runtimeStatus(), "Incomplete configuration")
        // The fixture tool directory is not a Homebrew path, so only the shared lookup finds this.
        try write(rig.paths.toolDirectories[0].appending(path: "ffmpeg"), executable: true)
        XCTAssertEqual(try runtimeStatus(), "Ready in a shared installation")
    }

    func testPartialPodcastWorkerBundleDoesNotFallBackToCheckout() throws {
        let rig = makeRig()
        let checkout = rig.paths.home.appending(path: "Documents/Projects/wilted/Producer", directoryHint: .isDirectory)
        let checkoutWorker = checkout.appending(path: "Workers/wilted_pipeline.py")
        let checkoutCapability = checkout.appending(path: "Runtime/src/wilted/execution_capability.py")
        try FileManager.default.createDirectory(at: checkoutWorker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: checkoutCapability.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("# checkout worker".utf8).write(to: checkoutWorker)
        try Data("# checkout capability".utf8).write(to: checkoutCapability)

        let package = rig.paths.resources.appending(path: "WiltedWorker", directoryHint: .isDirectory)
        let bundledWorker = package.appending(path: "Workers/wilted_pipeline.py")
        try FileManager.default.createDirectory(at: bundledWorker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("# bundled worker".utf8).write(to: bundledWorker)

        let paths = WiltedManagedAssetPaths(
            home: rig.paths.home,
            applicationSupport: rig.paths.applicationSupport,
            resources: rig.paths.resources,
            toolDirectories: rig.paths.toolDirectories,
            huggingFaceHub: rig.paths.huggingFaceHub,
            speechGPUCohortLock: rig.paths.speechGPUCohortLock,
            pythonOverride: URL(fileURLWithPath: "/usr/bin/true"),
            workerOverride: nil,
            pythonPathOverride: nil,
            localModelsDirectoryOverride: nil
        )
        let row = try XCTUnwrap(WiltedManagedAssets.makeInventory(
            paths: paths, artifacts: WiltedManagedAssets.pinnedArtifacts
        ).first { $0.id == "python-worker" })
        XCTAssertEqual(row.status, "Incomplete configuration")
    }

    func testCrashAfterCreatingEmptyStagingDirectoryCanRetry() async throws {
        let rig = makeRig()
        let stage = stagingDirectory(for: rig)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)

        await rig.manager.download(WiltedManagedAssets.parakeetID)

        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(row.status, "Installed for Wilted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    func testCompleteStagingWithBothMarkersCanBePublishedAfterCrash() async throws {
        let rig = makeRig()
        let stage = stagingDirectory(for: rig)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        for artifact in rig.artifacts {
            try rig.contents[artifact.filename]!.write(to: stage.appending(path: artifact.filename))
        }
        let manifest = WiltedManagedAssetManifest(
            schemaVersion: 1,
            bundleIdentifier: "com.zerodelta.wilted.mac",
            assetID: WiltedManagedAssets.parakeetID,
            revision: WiltedManagedAssets.parakeetRevision,
            files: rig.artifacts.map {
                .init(name: $0.filename, byteCount: $0.byteCount, sha256: $0.sha256)
            },
            installedAt: Date()
        )
        let marker = WiltedManagedAssetManifest(
            schemaVersion: 1,
            bundleIdentifier: "com.zerodelta.wilted.mac",
            assetID: WiltedManagedAssets.parakeetID,
            revision: WiltedManagedAssets.parakeetRevision,
            files: [],
            installedAt: nil
        )
        let encoder = JSONEncoder()
        try encoder.encode(manifest).write(to: stage.appending(path: "wilted-manifest.json"))
        try encoder.encode(marker).write(to: stage.appending(path: ".wilted-download-in-progress"))

        await rig.manager.download(WiltedManagedAssets.parakeetID)

        let row = try XCTUnwrap(rig.manager.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(row.status, "Installed for Wilted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        let counts = await rig.attempts.counts()
        XCTAssertEqual(counts.remote, 0)
    }

    private func makeRig(
        fixtureContents contentsOverride: [String: Data]? = nil,
        artifacts: [WiltedManagedAssetArtifact]? = nil,
        gate: TransferGate? = nil,
        beforeCopy: (@Sendable (URL?) throws -> Void)? = nil
    ) -> Rig {
        let contents = contentsOverride ?? Self.fixtureContents()
        var canonicalTemporaryDirectory = [CChar](repeating: 0, count: Int(PATH_MAX))
        let temporaryDirectory = FileManager.default.temporaryDirectory
        guard Darwin.realpath(temporaryDirectory.path, &canonicalTemporaryDirectory) != nil else {
            fatalError("Could not canonicalize fixture temporary directory")
        }
        let canonicalRoot = URL(
            filePath: String(cString: canonicalTemporaryDirectory),
            directoryHint: .isDirectory
        )
        let root = canonicalRoot
            .appending(path: "WiltedManagedAssetsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let artifacts = artifacts ?? makeArtifacts(contents: contents)
        let attempts = TransferAttempts()
        let paths = WiltedManagedAssetPaths(
            home: root,
            applicationSupport: root.appending(path: "Library/Application Support", directoryHint: .isDirectory),
            resources: root.appending(path: "Resources", directoryHint: .isDirectory),
            toolDirectories: [root.appending(path: "bin", directoryHint: .isDirectory)],
            huggingFaceHub: root.appending(path: "cache/huggingface/hub", directoryHint: .isDirectory),
            speechGPUCohortLock: root.appending(path: "speech-stack/.state/gpu.lock"),
            pythonOverride: nil,
            workerOverride: nil,
            pythonPathOverride: nil,
            localModelsDirectoryOverride: nil
        )
        let manager = WiltedManagedAssets(
            paths: paths,
            artifacts: artifacts,
            transfer: FixtureTransfer(contents: contents, gate: gate, attempts: attempts, beforeCopy: beforeCopy)
        )
        return Rig(root: root, paths: paths, artifacts: artifacts, contents: contents, manager: manager, attempts: attempts)
    }

    @discardableResult
    private func installSharedCache(
        in rig: Rig, overrides: [String: Data] = [:]
    ) throws -> (blobs: URL, snapshot: URL) {
        let modelRoot = rig.paths.huggingFaceHub.appending(
            path: "models--rahulsharmavishwakarma--vesper-parakeet-tdt-0.6b-v3-mlx-bf16",
            directoryHint: .isDirectory
        )
        let blobs = modelRoot.appending(path: "blobs", directoryHint: .isDirectory)
        let snapshot = modelRoot.appending(
            path: "snapshots/\(WiltedManagedAssets.parakeetRevision)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        for artifact in rig.artifacts {
            let blob = blobs.appending(path: "fixture-\(artifact.filename)")
            try (overrides[artifact.filename] ?? rig.contents[artifact.filename]!).write(to: blob)
            try FileManager.default.createSymbolicLink(
                at: snapshot.appending(path: artifact.filename), withDestinationURL: blob
            )
        }
        return (blobs, snapshot)
    }

    private func stagingDirectory(for rig: Rig) -> URL {
        rig.paths.applicationSupport
            .appending(path: "Wilted/Models", directoryHint: .isDirectory)
            .appending(
                path: ".\(WiltedManagedAssets.parakeetDirectoryName)-\(WiltedManagedAssets.parakeetRevision).partial",
                directoryHint: .isDirectory
            )
    }

    /// Writes the staged worker bundle layout the inventory expects, minus one optional file.
    private func stageWorkerBundle(in rig: Rig, excluding excluded: String? = nil) throws {
        let package = rig.paths.resources.appending(path: "WiltedWorker", directoryHint: .isDirectory)
        for relativePath in PodcastPipelineSourceResolver.requiredBundleFiles where relativePath != excluded {
            let url = package.appending(path: relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data("# staged".utf8).write(to: url)
        }
    }

    private static func fixtureContents() -> [String: Data] {
        [
            "config.json": Data("{\"fixture\":true}".utf8),
            "model.safetensors": Data("fixture model weights".utf8),
        ]
    }

    private func makeArtifacts(
        contents: [String: Data], wrongModelDigest: Bool = false
    ) -> [WiltedManagedAssetArtifact] {
        contents.keys.sorted().map { filename in
            let data = contents[filename]!
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return WiltedManagedAssetArtifact(
                filename: filename,
                byteCount: Int64(data.count),
                sha256: wrongModelDigest && filename == "model.safetensors" ? String(repeating: "0", count: 64) : hash,
                remoteURL: URL(string: "https://huggingface.co/fixture/model/resolve/pinned/\(filename)")!
            )
        }
    }
}
