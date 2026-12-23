import AppKit
import Foundation
import SwiftUI
import WiltedDomain
import WiltedProducer
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedTranscriptionLocationTests: XCTestCase {
    private let digest = "sha256:" + String(repeating: "a", count: 64)

    private func configDocument(imageDigest: String) -> [String: Any] {
        [
            "version": 1,
            "project": "wilted-test-project",
            "region": "us-central1",
            "bucket": "wilted-transcription-wilted-test-project",
            "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-project.iam.gserviceaccount.com",
            "imageDigest": imageDigest,
        ]
    }

    @discardableResult
    private func writeCloudConfig(
        in directory: URL, imageDigest: String? = nil, mode: Int = 0o600
    ) throws -> URL {
        let url = directory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName, isDirectory: false)
        let data = try JSONSerialization.data(
            withJSONObject: configDocument(imageDigest: imageDigest ?? digest), options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    private func makeModel(directory: URL) -> WiltedMacModel {
        WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            preferences: WiltedMacTestPreferences.ephemeral())
    }

    func testMissingStoredSettingDecodesLocalAndUnknownSnapshotFailsClosed() throws {
        let legacy = #"{"version":1,"refreshPolicy":{"kind":"manual"},"downloadPolicy":"manual","processingPolicy":{"kind":"immediate"},"transcriptPolicy":"bestAvailable","removeAds":true}"#
        let legacySettings = try JSONDecoder().decode(WiltedAutomationSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(legacySettings.transcriptionModel, .parakeet)
        XCTAssertEqual(legacySettings.transcriptionModel.location, .onThisMac)

        XCTAssertEqual(WiltedAutomationTranscriptionModel.cloud.rawValue, "cloud-parakeet-0.6b-v3-int8")
        let cloudSettings = WiltedAutomationSettings.defaults.settingTranscriptionModel(.cloud)
        let encoded = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(cloudSettings)) as? [String: Any])
        XCTAssertEqual(encoded["transcriptionModel"] as? String, "cloud-parakeet-0.6b-v3-int8")
        XCTAssertEqual(
            try JSONDecoder().decode(
                WiltedAutomationSettings.self, from: JSONEncoder().encode(cloudSettings)).transcriptionModel,
            .cloud)

        let unknown = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"some-future-model","removeAds":true}"#.utf8))
        XCTAssertEqual(unknown.unrecognizedTranscriptionModel, "some-future-model")
        XCTAssertFalse(unknown.transcriptionRevisionIsCurrent, "an unknown model snapshot is never run as local")
    }

    private func assertCloudUnavailable(root: URL, name: String) async {
        let configURL = root.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        XCTAssertNil(PodcastCloudTranscriptionConfig.load(from: configURL), name)
        let model = makeModel(directory: root)
        XCTAssertEqual(model.cloudTranscriptionConfigURL.standardizedFileURL, configURL.standardizedFileURL, name)
        XCTAssertTrue(model.cloudTranscriptionConfigURL.path.hasPrefix(root.path), name)
        XCTAssertFalse(model.isCloudTranscriptionAvailable, name)
        await model.selectTranscriptionModel(.cloud)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet, name)
        await model.close()
    }

    func testCloudIsUnavailableWhenConfigIsMissingSymlinkWrongModeOrInvalidDigest() async throws {
        let missingRoot = wiltedTemporaryDirectory("cloud-config-missing")
        await assertCloudUnavailable(root: missingRoot, name: "missing")

        let symlinkRoot = wiltedTemporaryDirectory("cloud-config-symlink")
        let targetDirectory = symlinkRoot.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let target = try writeCloudConfig(in: targetDirectory)
        try FileManager.default.createSymbolicLink(
            at: symlinkRoot.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName),
            withDestinationURL: target)
        await assertCloudUnavailable(root: symlinkRoot, name: "symlink")

        let wrongModeRoot = wiltedTemporaryDirectory("cloud-config-mode")
        _ = try writeCloudConfig(in: wrongModeRoot, mode: 0o644)
        await assertCloudUnavailable(root: wrongModeRoot, name: "not-0600")

        let invalidDigestRoot = wiltedTemporaryDirectory("cloud-config-digest")
        _ = try writeCloudConfig(
            in: invalidDigestRoot, imageDigest: "sha256:" + String(repeating: "A", count: 64))
        await assertCloudUnavailable(root: invalidDigestRoot, name: "invalid-digest")
    }

    func testConfigLoaderRejectsEveryUnsafeOrMalformedShape() throws {
        func writeRaw(_ name: String, _ data: Data) throws -> URL {
            let root = wiltedTemporaryDirectory("cloud-config-\(name)")
            let url = root.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
            try data.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        }
        func json(_ edit: (inout [String: Any]) -> Void) throws -> Data {
            var document = configDocument(imageDigest: digest)
            edit(&document)
            return try JSONSerialization.data(withJSONObject: document)
        }
        let valid = try writeRaw("valid", try json { _ in })
        XCTAssertNotNil(PodcastCloudTranscriptionConfig.load(from: valid), "the baseline document loads")

        let rejected: [(String, Data)] = [
            ("extra-key", try json { $0["token"] = "x" }),
            ("missing-key", try json { $0.removeValue(forKey: "job") }),
            ("version-bool", try json { $0["version"] = true }),
            ("version-float", Data(String(decoding: try json { _ in }, as: UTF8.self)
                .replacingOccurrences(of: "\"version\":1", with: "\"version\":1.5").utf8)),
            ("version-two", try json { $0["version"] = 2 }),
            ("service-account-other-project",
             try json { $0["serviceAccount"] = "wilted-transcription@other-project-1.iam.gserviceaccount.com" }),
            ("not-json", Data("not json".utf8)),
            ("invalid-utf8", Data([0x7B, 0xFF, 0xFE, 0x7D])),
            ("oversize", Data(repeating: 0x20, count: 65_537)),
        ]
        for (name, data) in rejected {
            XCTAssertNil(PodcastCloudTranscriptionConfig.load(from: try writeRaw(name, data)), name)
        }

        let linkRoot = wiltedTemporaryDirectory("cloud-config-hardlink")
        let hardLink = linkRoot.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        try FileManager.default.linkItem(at: valid, to: hardLink)
        XCTAssertNil(PodcastCloudTranscriptionConfig.load(from: hardLink), "a hard-linked config is refused")
        XCTAssertNil(PodcastCloudTranscriptionConfig.load(
            from: URL(string: "relative/cloud-transcription.json")!), "a relative path is refused")
    }

    func testCloudAdmissionBindsImageDigestAndSurvivesSettingChangeAndPrepareAgainRebuild() async throws {
        let root = wiltedTemporaryDirectory("cloud-admission")
        _ = try writeCloudConfig(in: root)
        let model = makeModel(directory: root)

        XCTAssertTrue(model.isCloudTranscriptionAvailable)
        let config = try XCTUnwrap(model.cloudTranscriptionConfiguration)
        XCTAssertEqual(config.imageDigest, digest)
        XCTAssertEqual(config.storeDirectory, root.appendingPathComponent("cloud-transcripts").path)
        XCTAssertTrue(config.storeDirectory.hasPrefix(root.path))

        await model.selectTranscriptionModel(.cloud)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cloud)
        let admitted = WiltedMacModel.preparationPolicySnapshot(
            from: model.automationSettings, cloudConfigURL: model.cloudTranscriptionConfigURL)
        XCTAssertEqual(admitted.transcriptionModel, .cloud)
        XCTAssertEqual(admitted.transcriptionModelRevision, digest)
        XCTAssertEqual(admitted.cloudTranscription, config)
        XCTAssertEqual(admitted.alignedTranscriptModel, "cloud-parakeet-0.6b-v3-int8")
        XCTAssertTrue(admitted.transcriptionRevisionIsCurrent)

        let localSettings = model.automationSettings.settingTranscriptionModel(.parakeet)
        let local = WiltedMacModel.preparationPolicySnapshot(
            from: localSettings, cloudConfigURL: model.cloudTranscriptionConfigURL)
        XCTAssertEqual(local.transcriptionModel, .parakeet)
        XCTAssertNil(local.transcriptionModelRevision)
        XCTAssertNotEqual(PodcastPreparationPipeline.policyDigest(admitted),
                          PodcastPreparationPipeline.policyDigest(local))
        XCTAssertNotEqual(admitted.alignedTranscriptModel, local.alignedTranscriptModel)

        // Changing the setting later does not rewrite the admitted job, and the
        // Prepare Again rebuild keeps the Cloud model, digest and configuration.
        await model.selectTranscriptionModel(.parakeet)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet)
        XCTAssertEqual(admitted.transcriptionModel, .cloud)
        XCTAssertEqual(admitted.transcriptionModelRevision, digest)
        let alternate = WiltedMacModel.prepareAgainAlternateVoiceLevelPolicy(admitted)
        XCTAssertEqual(alternate.transcriptionModel, .cloud)
        XCTAssertEqual(alternate.transcriptionModelRevision, digest)
        XCTAssertEqual(alternate.cloudTranscription, config)
        XCTAssertTrue(alternate.transcriptionRevisionIsCurrent)
        await model.close()
    }

    func testPreparingSettingsShowsLocationAndSetupCommandWhenCloudIsUnavailable() async throws {
        let missingRoot = wiltedTemporaryDirectory("cloud-settings-missing")
        let missingModel = makeModel(directory: missingRoot)
        let missingText = try WiltedMacHeadless.recognizedText(
            WiltedMacSettingsView(model: missingModel).preparingCard,
            size: CGSize(width: 1_000, height: 1_400)
        ).joined(separator: " ")
        XCTAssertTrue(missingText.localizedCaseInsensitiveContains("On this Mac"), missingText)
        XCTAssertTrue(missingText.localizedCaseInsensitiveContains("Google Cloud"), missingText)
        // Text recognition can misread punctuation in the monospaced command, so the
        // rendered check uses plain words and the exact command is asserted directly.
        XCTAssertTrue(missingText.localizedCaseInsensitiveContains("not set up"), missingText)
        XCTAssertEqual(PodcastCloudTranscriptionConfig.setupCommand, "scripts/cloud-transcription.py setup --project PROJECT_ID --apply")
        await missingModel.close()

        let validRoot = wiltedTemporaryDirectory("cloud-settings-valid")
        _ = try writeCloudConfig(in: validRoot)
        let validModel = makeModel(directory: validRoot)
        let validText = try WiltedMacHeadless.recognizedText(
            WiltedMacSettingsView(model: validModel).preparingCard,
            size: CGSize(width: 1_000, height: 1_400)
        ).joined(separator: " ")
        XCTAssertTrue(validText.localizedCaseInsensitiveContains("Google Cloud"), validText)
        XCTAssertFalse(validText.localizedCaseInsensitiveContains("not set up"), validText)
        await validModel.close()
    }

    // MARK: Where queued episodes will run (W-INV-054)

    private func queuedEpisode(_ id: String) -> WiltedMacEpisode {
        var episode = WiltedMacEpisode(
            id: id, title: id, feedTitle: "A show", summary: "", artworkURL: nil,
            releasedAt: Date(timeIntervalSince1970: 1_699_000_000), publishedAt: nil,
            sourceDurationSeconds: 60, durationSeconds: 60, playbackSeconds: 0, downloadState: .completed)
        episode.preparationState = .preparing(stage: WiltedMacModel.preparationQueuedStage)
        return episode
    }

    private func queueEpisodes(_ ids: [String], on model: WiltedMacModel) {
        model.episodes = ids.map(queuedEpisode)
        model.preparationQueue = WiltedMacPreparationQueue()
        for id in ids {
            model.preparationQueue.enter(WiltedMacWaitingPreparation(id: id, title: id, source: "A show"))
        }
    }

    private func folded(_ lines: [String]) -> String {
        lines.joined().replacingOccurrences(of: " ", with: "").lowercased()
    }

    func testQueuedLabelsNameTheLocationFromTheCurrentSetting() {
        XCTAssertEqual(WiltedTranscriptionLocation.googleCloud.queuedLabel, "Queued · Google Cloud")
        XCTAssertEqual(WiltedTranscriptionLocation.onThisMac.queuedLabel, "Queued · On this Mac")
        XCTAssertEqual(
            WiltedMacSettingsView.queuedTranscriptionText(count: 2, location: .googleCloud),
            "2 queued episodes will transcribe on Google Cloud.")
        XCTAssertEqual(
            WiltedMacSettingsView.queuedTranscriptionText(count: 1, location: .onThisMac),
            "1 queued episode will transcribe on this Mac.")
        XCTAssertNil(WiltedMacSettingsView.queuedTranscriptionText(count: 0, location: .googleCloud))
    }

    func testQueuedLarderRowReadsQueuedGoogleCloudWhenCloudIsSelected() async throws {
        let model = makeModel(directory: wiltedTemporaryDirectory("queued-row-location"))
        queueEpisodes(["queued-one"], on: model)
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let row = try XCTUnwrap(model.episodes.first)

        XCTAssertEqual(larder.activeStatusLabel(for: row), "Queued · On this Mac")
        // The setting is read when the row draws, never stored with the queued job.
        model.automationSettings = model.automationSettings.settingTranscriptionModel(.cloud)
        XCTAssertEqual(larder.activeStatusLabel(for: row), "Queued · Google Cloud")
        let shown = folded(try WiltedMacHeadless.recognizedText(
            larder.larderRow(row, position: 1, count: 1, showsGroupName: false),
            size: CGSize(width: 760, height: 110)))
        XCTAssertTrue(shown.contains("queued"), shown)
        XCTAssertTrue(shown.contains("googlecloud"), shown)
        await model.close()
    }

    func testSettingsNamesWhereQueuedEpisodesWillTranscribeOnlyWhenSomeWait() async throws {
        let model = makeModel(directory: wiltedTemporaryDirectory("queued-settings-location"))
        model.automationSettings = model.automationSettings.settingTranscriptionModel(.cloud)

        queueEpisodes(["queued-one", "queued-two"], on: model)
        XCTAssertEqual(model.preparationCounts.waiting, 2)
        let two = folded(try WiltedMacHeadless.recognizedText(
            WiltedMacSettingsView(model: model).preparingCard,
            size: CGSize(width: 1_000, height: 1_400)))
        XCTAssertTrue(two.contains("2queuedepisodeswilltranscribeongooglecloud"), two)

        queueEpisodes([], on: model)
        XCTAssertEqual(model.preparationCounts.waiting, 0)
        let none = folded(try WiltedMacHeadless.recognizedText(
            WiltedMacSettingsView(model: model).preparingCard,
            size: CGSize(width: 1_000, height: 1_400)))
        XCTAssertFalse(none.contains("queuedepisode"), none)
        await model.close()
    }

    // MARK: On this Mac restores the last local model

    private struct IdleTransfer: WiltedManagedAssetTransferring {
        func transfer(
            _ artifact: WiltedManagedAssetArtifact, from source: URL?, to destination: URL,
            progress: @escaping @MainActor @Sendable (Int64) -> Void
        ) async throws -> WiltedManagedAssetTransferReceipt {
            throw WiltedManagedAssetError.http
        }
    }

    /// A fake speech daemon whose Cohere asset state a test sets.
    private final class FakeDaemon: @unchecked Sendable {
        private let lock = NSLock()
        private var asset: String
        init(_ asset: String) { self.asset = asset }
        func set(_ asset: String) { lock.withLock { self.asset = asset } }
        var reader: WiltedManagedAssets.SpeechDaemonStatusReader {
            { [self] _ in
                let asset = lock.withLock { self.asset }
                return ["capabilities": [
                    "schema": 1,
                    "stt_models": ["cohere-transcribe-2.0-q4"],
                    "cohere": ["runtime_ready": true, "assets": ["cohere-transcribe-2.0-q4": asset]],
                ] as [String: Any]]
            }
        }
    }

    private func fakeAssets(_ daemon: FakeDaemon, name: String) -> WiltedManagedAssets {
        let root = wiltedTemporaryDirectory(name)
        return WiltedManagedAssets(
            paths: WiltedManagedAssetPaths(
                home: root,
                applicationSupport: root.appending(path: "app-support", directoryHint: .isDirectory),
                resources: root.appending(path: "resources", directoryHint: .isDirectory),
                toolDirectories: [root.appending(path: "bin", directoryHint: .isDirectory)],
                huggingFaceHub: root.appending(path: "huggingface/hub", directoryHint: .isDirectory),
                speechGPUCohortLock: root.appending(path: "speech-stack/.state/gpu.lock"),
                pythonOverride: root.appending(path: "bin/python"),
                workerOverride: root.appending(path: "worker.py"),
                pythonPathOverride: root.appending(path: "src", directoryHint: .isDirectory),
                localModelsDirectoryOverride: root.appending(path: "models", directoryHint: .isDirectory)),
            transfer: IdleTransfer(), daemonStatusReader: daemon.reader)
    }

    func testOnThisMacRestoresCohereAndSurvivesRelaunch() async throws {
        let root = wiltedTemporaryDirectory("restore-cohere")
        _ = try writeCloudConfig(in: root)
        let preferences = WiltedMacTestPreferences.ephemeral()
        let daemon = FakeDaemon("installed")
        let assets = fakeAssets(daemon, name: "restore-cohere-assets")
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: root, preferences: preferences)

        await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cohere2BQ4)
        await model.selectTranscriptionModel(.cloud)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cloud)
        await model.selectOnThisMac(managedAssets: assets)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cohere2BQ4)

        await model.selectTranscriptionModel(.cloud)
        let relaunched = WiltedMacModel(arguments: [], stateDirectoryOverride: root, preferences: preferences)
        XCTAssertEqual(relaunched.automationSettings.transcriptionModel, .cloud)
        await relaunched.selectOnThisMac(managedAssets: assets)
        XCTAssertEqual(relaunched.automationSettings.transcriptionModel, .cohere2BQ4)
        await model.close()
        await relaunched.close()
    }

    func testOnThisMacFallsBackToParakeetWithoutForgettingCohere() async throws {
        let root = wiltedTemporaryDirectory("restore-fallback")
        _ = try writeCloudConfig(in: root)
        let preferences = WiltedMacTestPreferences.ephemeral()
        let daemon = FakeDaemon("installed")
        let assets = fakeAssets(daemon, name: "restore-fallback-assets")
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: root, preferences: preferences)

        await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets)
        await model.selectTranscriptionModel(.cloud)
        daemon.set("missing")
        await model.selectOnThisMac(managedAssets: assets)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet)
        XCTAssertEqual(model.lastLocalTranscriptionModel, .cohere2BQ4, "the fallback keeps the remembered model")

        // The daemon recovers: the next return to On this Mac restores Cohere.
        daemon.set("installed")
        await model.selectTranscriptionModel(.cloud)
        await model.selectOnThisMac(managedAssets: assets)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cohere2BQ4)
        await model.close()
    }

    // MARK: Google AI consent

    func testChoosingGoogleCloudAsksConsentOnceAndReviewAppearsAfterNotNow() async throws {
        let root = wiltedTemporaryDirectory("google-ai-consent-flow")
        _ = try writeCloudConfig(in: root)
        let preferences = WiltedMacTestPreferences.ephemeral()
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: root, preferences: preferences)
        addTeardownBlock { await model.close() }
        model.providers.setProvider(.openAIKey)

        XCTAssertFalse(model.isPresentingGoogleAIConsent)
        XCTAssertFalse(model.hasGoogleAIConsent)

        // First switch to Google Cloud opens the confirmation once.
        await model.selectTranscriptionModel(.cloud)
        XCTAssertTrue(model.isPresentingGoogleAIConsent)
        XCTAssertFalse(model.hasGoogleAIConsent)

        let paragraphs = WiltedGoogleAIConsent.paragraphs(macProviderName: "OpenAI").joined(separator: " ")
        for expected in [
            "Google Cloud", "Gemini", "OpenAI", "all shows",
            "transcript, title, and show notes", "two charged requests per episode",
            "already on this Mac", "Ad finding switches and per-show choices still apply",
        ] {
            XCTAssertTrue(paragraphs.contains(expected), "missing \(expected) in \(paragraphs)")
        }
        let sheetText = try WiltedMacHeadless.recognizedText(
            WiltedMacGoogleAIConsentSheet(model: model),
            size: CGSize(width: 520, height: 360)
        ).joined(separator: " ")
        XCTAssertTrue(sheetText.localizedCaseInsensitiveContains("Gemini"), sheetText)
        // Text recognition reads the final "I" as "l".
        XCTAssertTrue(sheetText.localizedCaseInsensitiveContains("OpenA"), sheetText)

        // "Not now" keeps Google Cloud selected for transcription only and does not re-ask.
        model.declineGoogleAIConsent()
        XCTAssertFalse(model.isPresentingGoogleAIConsent)
        XCTAssertFalse(model.hasGoogleAIConsent)
        XCTAssertTrue(WiltedGoogleAIConsent.wasAsked(in: preferences))
        XCTAssertEqual(model.automationSettings.transcriptionModel, .cloud)

        let declinedCard = try WiltedMacHeadless.recognizedText(
            WiltedMacSettingsView(model: model).preparingCard,
            size: CGSize(width: 1_000, height: 1_400)
        ).joined(separator: " ")
        XCTAssertTrue(declinedCard.localizedCaseInsensitiveContains("Review"), declinedCard)
        XCTAssertTrue(declinedCard.localizedCaseInsensitiveContains("Gemini"), declinedCard)
        XCTAssertTrue(declinedCard.localizedCaseInsensitiveContains("OpenA"), declinedCard)

        // Switching away and back does not re-ask after "Not now".
        await model.selectOnThisMac()
        await model.selectTranscriptionModel(.cloud)
        XCTAssertFalse(model.isPresentingGoogleAIConsent)

        // Review reopens the confirmation; confirming while On this Mac changes nothing else.
        await model.selectOnThisMac()
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet)
        model.reviewGoogleAIConsent()
        XCTAssertTrue(model.isPresentingGoogleAIConsent)
        model.confirmGoogleAIConsent()
        XCTAssertFalse(model.isPresentingGoogleAIConsent)
        XCTAssertTrue(model.hasGoogleAIConsent)
        XCTAssertEqual(preferences.bool(forKey: WiltedGoogleAIConsent.preferenceKey), true)
        XCTAssertEqual(model.automationSettings.transcriptionModel, .parakeet,
                       "confirming while On this Mac keeps On this Mac selected")

        // Choosing Google Cloud with consent saved does not ask again and hides Review.
        await model.selectTranscriptionModel(.cloud)
        XCTAssertFalse(model.isPresentingGoogleAIConsent)
        let allowedStatus = WiltedMacSettingsView.cloudTranscriptionStatusText(
            macProviderName: "OpenAI", hasGoogleAIConsent: true)
        XCTAssertTrue(allowedStatus.contains("Gemini") && allowedStatus.contains("OpenAI"), allowedStatus)
    }

    func testEarlierCloudSelectionAsksConsentOnceOnFirstKeepWithoutBlocking() async throws {
        let root = wiltedTemporaryDirectory("google-ai-consent-first-keep")
        _ = try writeCloudConfig(in: root)
        let preferences = WiltedMacTestPreferences.ephemeral()
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: root, preferences: preferences)
        addTeardownBlock { await model.close() }
        // Simulate an earlier version that already saved Google Cloud without asking Gemini consent.
        model.automationSettings = model.automationSettings.settingTranscriptionModel(.cloud)
        XCTAssertFalse(WiltedGoogleAIConsent.wasAsked(in: preferences))

        let mark = PodcastCloudRequestMark(requestID: UUID().uuidString.lowercased(), adFinding: .switchOff, spelling: .off)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud, removeAds: false
        ).withCloudRequest(mark)
        let snapshot = try JSONEncoder().encode(policy)
        let now = Timestamp(Date())
        let ticket = WorkTicket(
            kind: .podcastPreparation, subjectID: "ep-legacy-cloud",
            requestSequence: 1, state: .pending, policySnapshot: snapshot,
            requestedAt: now, updatedAt: now
        )

        XCTAssertTrue(model.startCloudPreparation(from: ticket, statedSeconds: 60),
                      "the Keep starts immediately without blocking on consent")
        XCTAssertTrue(model.isPresentingGoogleAIConsent)
        XCTAssertTrue(model.hasActiveCloudPreparation("ep-legacy-cloud"))

        model.declineGoogleAIConsent()
        XCTAssertFalse(model.isPresentingGoogleAIConsent)

        // A second Keep does not ask again.
        let secondMark = PodcastCloudRequestMark(requestID: UUID().uuidString.lowercased(), adFinding: .switchOff, spelling: .off)
        let secondTicket = WorkTicket(
            kind: .podcastPreparation, subjectID: "ep-legacy-cloud-2",
            requestSequence: 2, state: .pending,
            policySnapshot: try JSONEncoder().encode(policy.withCloudRequest(secondMark)),
            requestedAt: now, updatedAt: now
        )
        XCTAssertTrue(model.startCloudPreparation(from: secondTicket, statedSeconds: 60))
        XCTAssertFalse(model.isPresentingGoogleAIConsent)
    }
}
