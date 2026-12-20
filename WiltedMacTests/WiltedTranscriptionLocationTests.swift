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
}
