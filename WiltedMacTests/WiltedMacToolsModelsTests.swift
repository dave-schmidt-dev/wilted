import AppKit
import CryptoKit
import Foundation
import SwiftUI
import WiltedDomain
import WiltedProducer
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedMacToolsModelsTests: XCTestCase {
    private struct UnusedTransfer: WiltedManagedAssetTransferring {
        func transfer(
            _ artifact: WiltedManagedAssetArtifact,
            from source: URL?,
            to destination: URL,
            progress: @escaping @MainActor @Sendable (Int64) -> Void
        ) async throws -> WiltedManagedAssetTransferReceipt {
            throw WiltedManagedAssetError.http
        }
    }

    /// The daemon's capabilities reply as a test controls it. `state` is Cohere's asset state;
    /// nil means an older daemon with no `capabilities` at all.
    private final class DaemonCapabilities: @unchecked Sendable {
        private let lock = NSLock()
        private var asset: String?
        private var unreachable = false

        private let gate = DispatchSemaphore(value: 0)
        private var armed = false
        private var reads = 0
        private var gated = 0

        init(_ asset: String?) { self.asset = asset }

        func set(_ asset: String?) { lock.withLock { self.asset = asset; unreachable = false } }
        func goOffline() { lock.withLock { unreachable = true } }
        var readCount: Int { lock.withLock { reads } }
        var gatedReads: Int { lock.withLock { gated } }

        /// The next read answers with the state at that moment, but only once `release()` is called.
        func holdNextRead() { lock.withLock { armed = true } }
        func release() { gate.signal() }

        var reader: WiltedManagedAssets.SpeechDaemonStatusReader {
            { [self] _ in
                let held: Bool = lock.withLock {
                    reads += 1
                    defer { armed = false }
                    if armed { gated += 1 }
                    return armed
                }
                // The answer is decided before waiting, like a reply that was read and then arrived late.
                let (asset, unreachable) = lock.withLock { (self.asset, self.unreachable) }
                if held { gate.wait() }
                if unreachable { throw WiltedManagedAssets.DaemonUnreachableError() }
                guard let asset else { return ["resident_models": 0] }
                return ["capabilities": [
                    "schema": 1,
                    "stt_models": ["cohere-transcribe-2.0-q4"],
                    "cohere": ["runtime_ready": true, "assets": ["cohere-transcribe-2.0-q4": asset]],
                ] as [String: Any]]
            }
        }
    }

    private func fixturePaths(root: URL) -> WiltedManagedAssetPaths {
        WiltedManagedAssetPaths(
            home: root,
            applicationSupport: root.appending(path: "app-support", directoryHint: .isDirectory),
            resources: root.appending(path: "resources", directoryHint: .isDirectory),
            toolDirectories: [root.appending(path: "bin", directoryHint: .isDirectory)],
            huggingFaceHub: root.appending(path: "huggingface/hub", directoryHint: .isDirectory),
            speechGPUCohortLock: root.appending(path: "speech-stack/.state/gpu.lock"),
            pythonOverride: root.appending(path: "bin/python"),
            workerOverride: root.appending(path: "worker.py"),
            pythonPathOverride: root.appending(path: "src", directoryHint: .isDirectory),
            localModelsDirectoryOverride: root.appending(path: "models", directoryHint: .isDirectory)
        )
    }

    func testSettingsRendersFixtureBackedInventoryAndPrecisionLink() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"], suffix: "managed-assets-settings")
        let root = wiltedTemporaryDirectory("managed-assets-inventory")
        let assets = WiltedManagedAssets(paths: fixturePaths(root: root), transfer: UnusedTransfer())
        await assets.refresh()

        let modelRow = try XCTUnwrap(assets.rows.first { $0.id == WiltedManagedAssets.parakeetID })
        XCTAssertEqual(modelRow.status, "Not downloaded")
        XCTAssertTrue(modelRow.canDownload)
        let rowText = try WiltedMacHeadless.recognizedText(
            WiltedMacManagedAssetRow(row: modelRow), size: CGSize(width: 560, height: 260)
        ).joined(separator: " | ")
        XCTAssertTrue(rowText.contains("Parakeet transcription model"), rowText)
        XCTAssertTrue(rowText.contains("16-bit BF16"), rowText)
        XCTAssertTrue(rowText.contains("Download"), rowText)

        // Tall canvas: the selector pushes the asset rows below the default window height.
        let canvas = WiltedMacHeadless.windowCanvas
        let hosted = WiltedMacHeadless.hosted(
            WiltedMacSettingsView(model: model, managedAssets: assets),
            size: CGSize(width: canvas.width, height: canvas.height * 2)
        )
        defer { withExtendedLifetime(hosted.window) {} }
        let preparationText = try await visibleText(.preparing, model: model, hosted: hosted)
        for label in ["Transcription precision", "16-bit", "8-bit", "uses less memory", "Manage transcription model"] {
            XCTAssertTrue(preparationText.localizedCaseInsensitiveContains(label), preparationText)
        }
        XCTAssertEqual(model.automationSettings.transcriptionPrecision, .sixteenBit)

        let toolsText = try await visibleText(.toolsAndModels, model: model, hosted: hosted)
        for label in [
            "Tools & Models", "Transcription model", "Parakeet 0.6B", "Cohere 2B Q4",
            "On this Mac", "Speech helper", "Parakeet transcription model", "Not downloaded",
        ] {
            XCTAssertTrue(toolsText.localizedCaseInsensitiveContains(label), toolsText)
        }
        await model.close()
    }

    func testSharedCacheActionSaysItMakesAWiltedCopy() throws {
        let row = WiltedManagedAssets.Row(
            id: WiltedManagedAssets.parakeetID,
            title: "Parakeet transcription model",
            detail: "Verified model already in the shared cache",
            status: "Available in shared Hugging Face cache",
            bytes: nil,
            progress: nil,
            canDownload: true,
            canCancel: false,
            canRemove: false
        )
        let text = try WiltedMacHeadless.recognizedText(
            WiltedMacManagedAssetRow(row: row), size: CGSize(width: 560, height: 260)
        ).joined(separator: " | ")
        XCTAssertTrue(text.contains("Make a Wilted copy"), text)
    }

    /// The card shares a Settings tab with earlier sections, so it is on screen while one of
    /// them is still the current section. It must run its check then, not stay on "Checking…".
    func testTheCardChecksAvailabilityWhenItAppearsUnderAnEarlierSection() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"], suffix: "card-appears")
        let root = wiltedTemporaryDirectory("card-appears-assets")
        let assets = WiltedManagedAssets(
            paths: fixturePaths(root: root), transfer: UnusedTransfer(),
            daemonStatusReader: DaemonCapabilities("installed").reader
        )
        model.settingsSection = .about
        XCTAssertEqual(assets.availability(for: .cohere2BQ4), .checking)
        let hosted = WiltedMacHeadless.hosted(
            WiltedMacToolsModelsView(model: model, assetsOverride: assets), size: CGSize(width: 720, height: 900)
        )
        defer { withExtendedLifetime(hosted.window) {} }
        let deadline = Date().addingTimeInterval(10)
        while assets.availability(for: .cohere2BQ4) == .checking, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(model.settingsSection, .about)
        XCTAssertEqual(assets.availability(for: .cohere2BQ4), .ready)
        XCTAssertNotEqual(assets.availability(for: .parakeet), .checking)
        await model.close()
    }

    func testSelectorRendersEachAvailabilityStateDetailsFiguresAndNarrowWindow() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"], suffix: "selector-states")
        defer { Task { await model.close() } }
        let root = wiltedTemporaryDirectory("selector-states-assets")

        // 1. Not installed + expanded Details disclosure + narrow window layout.
        let daemon = DaemonCapabilities("missing")
        let assets = WiltedManagedAssets(
            paths: fixturePaths(root: root),
            transfer: UnusedTransfer(),
            daemonStatusReader: daemon.reader
        )
        await assets.refresh()

        let missingText = try WiltedMacHeadless.recognizedText(
            WiltedMacToolsModelsView(model: model, assetsOverride: assets, showsBenchmarkDetailsInitially: true),
            size: CGSize(width: 720, height: 1100)
        ).joined(separator: " ")
        for expected in [
            "Transcription model",
            "Parakeet 0.6B",
            "Recommended for limited RAM or lower resource use.",
            "8-bit uses less memory",
            "Listening > Preparing",
            "Cohere 2B Q4",
            "Higher accuracy in our speech benchmark. Uses more memory.",
            "Active",
            "Not installed",
            "speech_stack.model_assets install cohere-",
            "Copy command",
            "Check again",
            "Download",
            "Details",
            "63.5-minute podcast",
            "M5 Max",
            "34 s",
            "2.06 GB",
            "41 s",
            "5.08 GB",
            "Word errors on two publisher passages",
        ] {
            XCTAssertTrue(missingText.localizedCaseInsensitiveContains(expected), "Missing '\(expected)' in: \(missingText)")
        }
        XCTAssertFalse(missingText.contains("Cancel"), "Cohere has no in-app download to cancel")

        // Narrow window fits without dropping essential options or buttons.
        let narrowText = try WiltedMacHeadless.recognizedText(
            WiltedMacToolsModelsView(model: model, assetsOverride: assets),
            size: CGSize(width: 340, height: 1100)
        ).joined(separator: " ")
        for expected in ["Parakeet 0.6B", "Cohere 2B Q4", "Check again"] {
            XCTAssertTrue(narrowText.localizedCaseInsensitiveContains(expected), "Narrow view missing '\(expected)': \(narrowText)")
        }

        // 2. Partly installed, and the speech service not running: the state and the command.
        daemon.set("partial")
        await assets.refresh()
        let partialText = try WiltedMacHeadless.recognizedText(
            WiltedMacToolsModelsView(model: model, assetsOverride: assets),
            size: CGSize(width: 720, height: 900)
        ).joined(separator: " ")
        XCTAssertTrue(partialText.contains("Partly installed"), partialText)
        XCTAssertTrue(partialText.contains("speech_stack.model_assets install"), partialText)
        daemon.set("invalid")
        await assets.refresh()
        let invalidText = try WiltedMacHeadless.recognizedText(
            WiltedMacToolsModelsView(model: model, assetsOverride: assets),
            size: CGSize(width: 720, height: 900)
        ).joined(separator: " ")
        XCTAssertTrue(invalidText.contains("damaged"), invalidText)
        XCTAssertTrue(invalidText.contains("speech_stack.model_assets install"), invalidText)
        XCTAssertTrue(invalidText.contains("Copy command"), invalidText)
        XCTAssertFalse(invalidText.contains("Speech worker update required"), invalidText)
        daemon.goOffline()
        await assets.refresh()
        let offlineText = try WiltedMacHeadless.recognizedText(
            WiltedMacToolsModelsView(model: model, assetsOverride: assets),
            size: CGSize(width: 720, height: 900)
        ).joined(separator: " ")
        XCTAssertTrue(offlineText.contains("Speech service not running"), offlineText)

        // 3. Old daemon state: the update-required message, with the install command, Copy command and Check again.
        let oldDaemon = DaemonCapabilities(nil)
        let oldDaemonAssets = WiltedManagedAssets(
            paths: fixturePaths(root: root),
            transfer: UnusedTransfer(),
            daemonStatusReader: oldDaemon.reader
        )
        await oldDaemonAssets.refresh()
        let oldDaemonText = try WiltedMacHeadless.recognizedText(
            WiltedMacToolsModelsView(model: model, assetsOverride: oldDaemonAssets),
            size: CGSize(width: 720, height: 900)
        ).joined(separator: " ")
        XCTAssertTrue(oldDaemonText.contains("Speech worker update required"), oldDaemonText)
        XCTAssertTrue(oldDaemonText.contains("speech_stack.model_assets install cohere-"), oldDaemonText)
        XCTAssertTrue(oldDaemonText.contains("Copy command"), oldDaemonText)
        XCTAssertTrue(oldDaemonText.contains("Check again"), oldDaemonText)

        // 4. Installed: offered with no install command or Check again.
        daemon.set("installed")
        await assets.refresh()
        let installedText = try WiltedMacHeadless.recognizedText(
            WiltedMacToolsModelsView(model: model, assetsOverride: assets),
            size: CGSize(width: 720, height: 900)
        ).joined(separator: " ")
        XCTAssertFalse(installedText.contains("Check again"), installedText)
        XCTAssertFalse(installedText.contains("model_assets install"), installedText)
        await model.close()
    }

    func testPersistenceUnknownDecodingPolicyDigestsAndRefusedSelectionKeepsPreviousSelection() async throws {
        // Missing and unknown values decode explicitly to Parakeet.
        let legacy = #"{"version":1,"refreshPolicy":{"kind":"manual"},"downloadPolicy":"manual","processingPolicy":{"kind":"immediate"},"transcriptPolicy":"bestAvailable","removeAds":true}"#
        let legacySettings = try JSONDecoder().decode(WiltedAutomationSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(legacySettings.transcriptionModel, .parakeet)

        let unknown = #"{"version":1,"refreshPolicy":{"kind":"manual"},"downloadPolicy":"manual","processingPolicy":{"kind":"immediate"},"transcriptPolicy":"bestAvailable","transcriptionModel":"future-cohere-9b","removeAds":true}"#
        let unknownSettings = try JSONDecoder().decode(WiltedAutomationSettings.self, from: Data(unknown.utf8))
        XCTAssertEqual(unknownSettings.transcriptionModel, .parakeet)
        XCTAssertEqual(
            try JSONDecoder().decode(WiltedAutomationTranscriptionModel.self, from: Data(#""unknown-model""#.utf8)),
            .parakeet
        )

        // Policy digests stay unchanged for Parakeet 16-bit and 8-bit, distinct for Cohere, and fixed Q4 regardless of precision.
        let p16 = WiltedMacModel.preparationPolicySnapshot(from: .defaults)
        let p8 = WiltedMacModel.preparationPolicySnapshot(
            from: .defaults, transcriptionPrecision: .eightBit
        )
        let c16 = WiltedMacModel.preparationPolicySnapshot(
            from: .defaults.settingTranscriptionModel(.cohere2BQ4), transcriptionPrecision: .sixteenBit
        )
        let c8 = WiltedMacModel.preparationPolicySnapshot(
            from: .defaults.settingTranscriptionModel(.cohere2BQ4), transcriptionPrecision: .eightBit
        )
        XCTAssertEqual(p16.alignedTranscriptModel, "mlx-community/parakeet-tdt-0.6b-v3")
        XCTAssertEqual(p8.alignedTranscriptModel, "wilted/parakeet-tdt-0.6b-v3-int8")
        XCTAssertEqual(c16.alignedTranscriptModel, "cohere-transcribe-2.0-q4")
        XCTAssertEqual(c8.alignedTranscriptModel, "cohere-transcribe-2.0-q4")
        XCTAssertNotEqual(PodcastPreparationPipeline.policyDigest(p16), PodcastPreparationPipeline.policyDigest(p8))
        XCTAssertNotEqual(PodcastPreparationPipeline.policyDigest(c16), PodcastPreparationPipeline.policyDigest(p16))
        XCTAssertNotEqual(PodcastPreparationPipeline.policyDigest(c16), PodcastPreparationPipeline.policyDigest(p8))
        XCTAssertEqual(PodcastPreparationPipeline.policyDigest(c16), PodcastPreparationPipeline.policyDigest(c8))

        // Selecting Cohere while the daemon does not report it installed is refused and keeps
        // Parakeet, across relaunch; once it is installed the same choice switches and persists.
        let preferences = WiltedMacTestPreferences.ephemeral()
        let stateDirectory = wiltedTemporaryDirectory("transcription-model-persistence")
        let assetsRoot = wiltedTemporaryDirectory("transcription-model-persistence-assets")
        let daemon = DaemonCapabilities("missing")
        let assets = WiltedManagedAssets(
            paths: fixturePaths(root: assetsRoot),
            transfer: UnusedTransfer(),
            daemonStatusReader: daemon.reader
        )
        await assets.refresh()

        let first = WiltedMacModel(arguments: [], stateDirectoryOverride: stateDirectory, preferences: preferences)
        XCTAssertEqual(first.automationSettings.transcriptionModel, .parakeet)

        for refused in ["missing", "partial", "invalid", "unreachable", "older daemon"] {
            switch refused {
            case "missing": daemon.set("missing")
            case "partial": daemon.set("partial")
            case "invalid": daemon.set("invalid")
            case "unreachable": daemon.goOffline()
            default: daemon.set(nil)
            }
            await first.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets)
            XCTAssertEqual(first.automationSettings.transcriptionModel, .parakeet, "refused while \(refused)")
        }

        let relaunchedAfterRefusal = WiltedMacModel(
            arguments: [], stateDirectoryOverride: stateDirectory, preferences: preferences
        )
        XCTAssertEqual(relaunchedAfterRefusal.automationSettings.transcriptionModel, .parakeet)

        // The owner installs it, then chooses it: the choice re-reads the daemon and switches.
        daemon.set("installed")
        await first.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets)
        XCTAssertEqual(first.automationSettings.transcriptionModel, .cohere2BQ4)

        let relaunchedAfterSuccess = WiltedMacModel(
            arguments: [], stateDirectoryOverride: stateDirectory, preferences: preferences
        )
        XCTAssertEqual(relaunchedAfterSuccess.automationSettings.transcriptionModel, .cohere2BQ4)
    }

    /// A Cohere check that returns late must not overwrite a newer choice, and a cached
    /// "installed" must not let a switch succeed once the files are gone.
    func testALateCohereCheckNeverOverwritesANewerChoiceAndEverySwitchRechecksTheDaemon() async throws {
        let daemon = DaemonCapabilities("installed")
        let assets = WiltedManagedAssets(
            paths: fixturePaths(root: wiltedTemporaryDirectory("selection-race-assets")),
            transfer: UnusedTransfer(), daemonStatusReader: daemon.reader
        )
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("selection-race"),
            preferences: WiltedMacTestPreferences.ephemeral())
        await assets.refresh()
        XCTAssertEqual(assets.availability(for: .cohere2BQ4), .ready, "the cached state says installed")

        // The files disappear after the last check: the cached value must not carry the switch.
        daemon.set("missing")
        await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet, "a cached 'installed' is not evidence")
        XCTAssertEqual(assets.availability(for: .cohere2BQ4), .cohereUnavailable(.notInstalled))

        // Cohere is chosen while its check is pending; Parakeet is chosen before the check returns.
        daemon.set("installed")
        let before = daemon.gatedReads
        daemon.holdNextRead()
        let late = Task { @MainActor in await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets) }
        for _ in 0..<500 where daemon.gatedReads == before { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(daemon.gatedReads, before + 1, "the Cohere check is in flight")
        await model.selectTranscriptionModel(.parakeet, managedAssets: assets)
        daemon.release()
        await late.value
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet,
                       "the older Cohere request must not persist over the newer Parakeet choice")

        // A later, current choice still switches.
        await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cohere2BQ4)
    }

    /// A Google Cloud choice made while a Cohere check is pending supersedes it.
    func testALateCohereCheckNeverOverwritesANewerCloudChoice() async throws {
        let daemon = DaemonCapabilities("installed")
        let assets = WiltedManagedAssets(
            paths: fixturePaths(root: wiltedTemporaryDirectory("selection-cloud-race-assets")),
            transfer: UnusedTransfer(), daemonStatusReader: daemon.reader
        )
        let root = wiltedTemporaryDirectory("selection-cloud-race")
        let config: [String: Any] = [
            "version": 1, "project": "wilted-test-project", "region": "us-central1",
            "bucket": "wilted-transcription-wilted-test-project", "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-project.iam.gserviceaccount.com",
            "imageDigest": "sha256:" + String(repeating: "b", count: 64),
        ]
        let configURL = root.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        try JSONSerialization.data(withJSONObject: config).write(to: configURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: root, preferences: WiltedMacTestPreferences.ephemeral())
        XCTAssertTrue(model.isCloudTranscriptionAvailable)

        let before = daemon.gatedReads
        daemon.holdNextRead()
        let late = Task { @MainActor in await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets) }
        for _ in 0..<500 where daemon.gatedReads == before { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(daemon.gatedReads, before + 1, "the Cohere check is in flight")
        await model.selectTranscriptionModel(.cloud, managedAssets: assets)
        daemon.release()
        await late.value
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cloud,
                       "the older Cohere request must not persist over the newer Cloud choice")
    }

    /// An installed read that a newer Check again has superseded must not authorize the switch.
    func testASupersededInstalledReadNeverAuthorizesTheCohereSwitch() async throws {
        let daemon = DaemonCapabilities("installed")
        let assets = WiltedManagedAssets(
            paths: fixturePaths(root: wiltedTemporaryDirectory("superseded-read-assets")),
            transfer: UnusedTransfer(), daemonStatusReader: daemon.reader
        )
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("superseded-read"),
            preferences: WiltedMacTestPreferences.ephemeral())

        let before = daemon.gatedReads
        daemon.holdNextRead()
        let selection = Task { @MainActor in await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets) }
        for _ in 0..<500 where daemon.gatedReads == before { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(daemon.gatedReads, before + 1, "the selection's read of 'installed' is in flight")

        // The files go away and a newer Check again publishes that before the older read returns.
        daemon.set("missing")
        await assets.refresh()
        XCTAssertEqual(assets.availability(for: .cohere2BQ4), .cohereUnavailable(.notInstalled))
        daemon.release()
        await selection.value
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet,
                       "the superseded 'installed' read must not switch to Cohere")
        XCTAssertEqual(assets.availability(for: .cohere2BQ4), .cohereUnavailable(.notInstalled),
                       "and it does not overwrite the newer published state")
    }

    func testSwitchingModelStartsZeroAutomaticRepreparationsAndKeepsPreparedEpisodeAfterRefusedSelection() async throws {
        final class WorkerCallCounter: PodcastPipelineRunning, @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var calls: Int { lock.withLock { count } }
            func run(
                request: Data,
                onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
            ) async throws -> Data {
                lock.withLock { count += 1 }
                throw PodcastPreparationError.workerUnavailable("automatic re-prepare must not run")
            }
        }

        let directory = wiltedTemporaryDirectory("model-switch-no-auto-reprepare")
        let workerCounter = WorkerCallCounter()
        let preferences = WiltedMacTestPreferences.ephemeral()
        // A durable, playable episode: a stored ready revision with media on disk, timed cues,
        // a listening position and a recorded preparation outcome.
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let episodeID = try await installPreparedLarderEpisode(
            into: store, directory: directory, suffix: "switch-durable", durationSeconds: 600, playbackSeconds: 90)
        let readyBeforeValue = try await store.readyRevision(for: episodeID)
        let readyBefore = try XCTUnwrap(readyBeforeValue)
        try await store.save(transcript: try Transcript(
            itemID: episodeID, revisionID: readyBefore.revision.revisionID, availability: .available,
            text: "Welcome back.", timing: .aligned,
            cues: [try TranscriptCue(startSeconds: 0, endSeconds: 2, text: "Welcome back.")],
            updatedAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_000))))
        let transcriptBefore = try await store.transcript(for: episodeID, revisionID: readyBefore.revision.revisionID)
        let outcomeBefore = try await store.preparationOutcome(
            for: episodeID, revisionID: readyBefore.revision.revisionID)
        let mediaBefore = try Data(contentsOf: readyBefore.mediaURL)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { _ in store },
            podcastPipelineRunnerFactory: { workerCounter }, preferences: preferences
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertTrue(model.episodes.contains { $0.id == episodeID.rawValue }, "the seeded episode is in the library")
        let labeller = LabellerRequestCounter(preferences: preferences)
        let labellerBefore = labeller.count

        // Cohere not installed: the choice is refused and Parakeet stays selected.
        let daemon = DaemonCapabilities("missing")
        let assets = WiltedManagedAssets(
            paths: fixturePaths(root: wiltedTemporaryDirectory("switch-assets")),
            transfer: UnusedTransfer(), daemonStatusReader: daemon.reader
        )
        await assets.refresh()
        await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet)

        // Once installed, the switch happens and still starts no preparation or label request.
        daemon.set("installed")
        await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets)
        await model.libraryFollowUps.drain()

        XCTAssertEqual(model.automationSettings.transcriptionModel, .cohere2BQ4)
        XCTAssertEqual(workerCounter.calls, 0, "Switching models must start zero automatic re-preparations")
        XCTAssertEqual(labeller.count, labellerBefore, "Switching models must start zero online label requests")
        XCTAssertTrue(model.podcastPreparationTasks.isEmpty)
        XCTAssertTrue(model.preparationQueue.isEmpty)

        // The stored episode is the same published version: revision, media bytes, cues, outcome and place.
        let readyAfterValue = try await store.readyRevision(for: episodeID)
        let readyAfter = try XCTUnwrap(readyAfterValue)
        XCTAssertEqual(readyAfter, readyBefore)
        XCTAssertEqual(try Data(contentsOf: readyAfter.mediaURL), mediaBefore)
        let transcriptAfter = try await store.transcript(for: episodeID, revisionID: readyBefore.revision.revisionID)
        XCTAssertEqual(transcriptAfter, transcriptBefore)
        XCTAssertEqual(transcriptAfter?.cues?.map(\.text), ["Welcome back."])
        let outcomeAfter = try await store.preparationOutcome(
            for: episodeID, revisionID: readyBefore.revision.revisionID)
        XCTAssertEqual(outcomeAfter, outcomeBefore)
        let playbackAfter = try await store.playbackState(for: episodeID, revisionID: readyBefore.revision.revisionID)
        XCTAssertEqual(playbackAfter?.positionSeconds, 90)
        let row = try XCTUnwrap(model.episodes.first { $0.id == episodeID.rawValue })
        XCTAssertTrue(row.isReadyMediaAvailable, "the episode stays playable")
        if case .failed = row.preparationState { XCTFail("the switch must not fail the prepared episode") }
        await model.close()
    }

    private func visibleText(
        _ section: WiltedMacSettingsSection,
        model: WiltedMacModel,
        hosted: (view: NSHostingView<AnyView>, window: NSWindow)
    ) async throws -> String {
        let scrollView = try XCTUnwrap(WiltedMacHeadless.destinationScrollView(in: hosted.view))
        let previousOrigin = scrollView.contentView.bounds.origin
        let previousSection = model.settingsSection
        model.settingsSection = section
        let reached = await WiltedMacHeadless.eventually("Settings scrolls to \(section.title)") {
            hosted.window.displayIfNeeded()
            hosted.view.layoutSubtreeIfNeeded()
            return model.settingsSection == section
                && (previousSection == section || scrollView.contentView.bounds.origin != previousOrigin)
        }
        XCTAssertTrue(reached)
        return try WiltedMacHeadless.recognizedText(in: hosted.view).joined(separator: " ")
    }
}
