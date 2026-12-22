import Foundation
import XCTest
import WiltedProducer
@testable import WiltedMac

/// The `settings` and `set` commands. A change counts only when a fresh read of the saved
/// preferences gives it back, and anything that can spend money waits for `confirm`.
extension WiltedMacControlSettingsCommandTests {
    private static let defaults: [String: String] = [
        "transcription": "parakeet", "processing": "immediate", "off-peak-window": "none", "refresh": "manual",
        "download": "manual", "remove-ads": "on", "level-voices": "on", "auto-keep": "off",
        "prepare-downloaded": "off", "download-larder": "off", "kept-limit": "none",
        "cloud-window-limit": "0.50", "cloud-30-day-limit": "5.00",
    ]

    private func appRows(_ rig: Rig) async throws -> [String: String] {
        let response = await rig.commands.execute(.settings)
        XCTAssertTrue(response.ok, response.message)
        let rows = try XCTUnwrap(response.settings)
        XCTAssertEqual(rows.map(\.key), Self.appKeys)
        XCTAssertTrue(rows.allSatisfy { $0.customised == nil })
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0.value) })
    }

    private func set(
        _ rig: Rig, _ key: String, _ value: String, confirm: Bool = false
    ) async -> WiltedMacControlResponse {
        await rig.commands.execute(.set(key: key, value: value, confirm: confirm))
    }

    private func writeCloudConfig(_ model: WiltedMacModel) throws {
        let document: [String: Any] = [
            "version": 1, "project": "wilted-test-project", "region": "us-central1",
            "bucket": "wilted-transcription-wilted-test-project", "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-project.iam.gserviceaccount.com",
            "imageDigest": "sha256:" + String(repeating: "a", count: 64),
        ]
        let url = model.cloudTranscriptionConfigURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private struct NoTransfer: WiltedManagedAssetTransferring {
        func transfer(
            _ artifact: WiltedManagedAssetArtifact, from source: URL?, to destination: URL,
            progress: @escaping @MainActor @Sendable (Int64) -> Void
        ) async throws -> WiltedManagedAssetTransferReceipt {
            throw WiltedManagedAssetError.http
        }
    }

    /// Managed assets whose speech daemon reports Cohere with `state`, or is unreachable when nil.
    private func assets(cohere state: String?) async -> WiltedManagedAssets {
        let root = wiltedTemporaryDirectory("ctl-settings-assets")
        let paths = WiltedManagedAssetPaths(
            home: root, applicationSupport: root.appending(path: "app-support", directoryHint: .isDirectory),
            resources: root.appending(path: "resources", directoryHint: .isDirectory),
            toolDirectories: [root.appending(path: "bin", directoryHint: .isDirectory)],
            huggingFaceHub: root.appending(path: "huggingface/hub", directoryHint: .isDirectory),
            speechGPUCohortLock: root.appending(path: "speech-stack/.state/gpu.lock"),
            pythonOverride: root.appending(path: "bin/python"), workerOverride: root.appending(path: "worker.py"),
            pythonPathOverride: root.appending(path: "src", directoryHint: .isDirectory),
            localModelsDirectoryOverride: root.appending(path: "models", directoryHint: .isDirectory))
        let assets: WiltedManagedAssets
        if let state {
            assets = WiltedManagedAssets(paths: paths, transfer: NoTransfer(), daemonStatusReader: { _ in
                ["capabilities": [
                    "schema": 1, "stt_models": ["cohere-transcribe-2.0-q4"],
                    "cohere": ["runtime_ready": true, "assets": ["cohere-transcribe-2.0-q4": state]],
                ] as [String: Any]]
            })
        } else {
            assets = WiltedManagedAssets(paths: paths, transfer: NoTransfer())
        }
        await assets.refresh()
        return assets
    }

    func testSettingsListsEveryKeyAtItsDefault() async throws {
        let rig = try await makeRig("ctl-app-rows")
        let rows = try await appRows(rig)
        XCTAssertEqual(rows, Self.defaults)
    }

    func testEveryAppKeyIsSetReadBackAndRestored() async throws {
        let rig = try await makeRig("ctl-app-every-key")
        let initial = try await appRows(rig)
        let steps: [(key: String, value: String, restore: String)] = [
            ("transcription", "parakeet", "parakeet"), ("processing", "manual", "immediate"),
            ("refresh", "6", "manual"), ("refresh", "on-launch", "manual"), ("refresh", "24", "manual"),
            ("download", "newest-1", "manual"), ("download", "newest-3", "manual"), ("download", "all-new", "manual"),
            ("remove-ads", "off", "on"), ("level-voices", "off", "on"), ("auto-keep", "on", "off"),
            ("prepare-downloaded", "on", "off"), ("download-larder", "on", "off"), ("kept-limit", "5", "none"),
            ("cloud-window-limit", "0.25", "0.50"), ("cloud-30-day-limit", "2", "5"),
        ]
        for step in steps {
            let changed = await set(rig, step.key, step.value)
            XCTAssertTrue(changed.ok, "\(step.key): \(changed.message)")
            let rows = try await appRows(rig)
            for (key, value) in rows where key != step.key {
                XCTAssertEqual(value, initial[key], "\(step.key) changed \(key)")
            }
            let saved = WiltedMacModel.loadAutomationSettings(from: rig.model.preferences)
            XCTAssertEqual(WiltedMacControlAppSettings.value(
                try XCTUnwrap(WiltedMacControlAppKey(rawValue: step.key)), saved), rows[step.key])
            let restored = await set(rig, step.key, step.restore, confirm: true)
            XCTAssertTrue(restored.ok, "\(step.key): \(restored.message)")
        }
        let after = try await appRows(rig)
        XCTAssertEqual(after, initial)
    }

    func testOffPeakKeepsItsSavedWindowAndOtherwiseUsesTheSettingsDefault() async throws {
        let rig = try await makeRig("ctl-app-off-peak")
        let refusedFirst = await set(rig, "off-peak-window", "23:00-05:00")
        XCTAssertEqual(refusedFirst.code, .badRequest, "only while processing is off-peak")

        let on = await set(rig, "processing", "off-peak")
        XCTAssertTrue(on.ok, on.message)
        var rows = try await appRows(rig)
        XCTAssertEqual(rows["off-peak-window"], "22:00-06:00")

        let moved = await set(rig, "off-peak-window", "23:30-05:15")
        XCTAssertTrue(moved.ok, moved.message)
        let again = await set(rig, "processing", "off-peak")
        XCTAssertTrue(again.ok, again.message)
        rows = try await appRows(rig)
        XCTAssertEqual(rows["off-peak-window"], "23:30-05:15", "the saved window is kept")

        for value in ["22:00-22:00", "24:00-05:00", "22:60-05:00", "22:00", "22-05", "10:00-11:00-12:00", "ab:cd-ef:gh", "9:00-17:00"] {
            let bad = await set(rig, "off-peak-window", value)
            XCTAssertEqual(bad.code, .badRequest, value)
        }
        let prepare = await set(rig, "prepare-downloaded", "on")
        XCTAssertEqual(prepare.code, .badRequest, "off-peak already decides when episodes prepare")
        rows = try await appRows(rig)
        XCTAssertEqual(rows["off-peak-window"], "23:30-05:15")
        XCTAssertEqual(rows["prepare-downloaded"], "off")

        let manual = await set(rig, "processing", "manual")
        XCTAssertTrue(manual.ok, manual.message)
        let back = await set(rig, "processing", "off-peak")
        XCTAssertTrue(back.ok, back.message)
        rows = try await appRows(rig)
        XCTAssertEqual(rows["off-peak-window"], "22:00-06:00", "no saved window, so the Settings default")
    }

    func testTheDefaultOffPeakWindowIsTheOneTheSettingsScreenUses() async throws {
        let rig = try await makeRig("ctl-app-default-window")
        let screen = WiltedMacSettingsView(model: rig.model, policyBoard: nil, managedAssets: nil)
        XCTAssertEqual(screen.defaultOffPeakWindow, .controlDefault)
    }

    func testBadAppValuesAndKeysChangeNothing() async throws {
        let rig = try await makeRig("ctl-app-bad")
        let before = try await appRows(rig)
        let bad: [(String, String)] = [
            ("transcription", "whisper"), ("transcription", ""), ("processing", "later"), ("processing", "offpeak"),
            ("refresh", "5"), ("refresh", "0"), ("refresh", "-6"), ("refresh", "soon"), ("refresh", "6.5"),
            ("download", "some"), ("download", "newest-2"), ("remove-ads", "maybe"), ("level-voices", "default"),
            ("auto-keep", "1"), ("download-larder", "yes"), ("kept-limit", "0"), ("kept-limit", "-3"),
            ("kept-limit", "lots"), ("kept-limit", "unlimited"), ("cloud-window-limit", "-1"),
            ("cloud-window-limit", "1000.01"), ("cloud-window-limit", "abc"), ("cloud-window-limit", "nan"),
            ("cloud-30-day-limit", "1.005"), ("cloud-30-day-limit", ""), ("colour", "on"), ("speed", "1"),
        ]
        for (key, value) in bad {
            let response = await set(rig, key, value, confirm: true)
            XCTAssertEqual(response.code, .badRequest, "\(key) \(value)")
        }
        let after = try await appRows(rig)
        XCTAssertEqual(after, before)
    }

    func testSpendingChangesNeedConfirmAndLoweringALimitDoesNot() async throws {
        let rig = try await makeRig("ctl-app-spend")
        for (key, current, raised) in [
            ("cloud-window-limit", "0.50", "0.75"), ("cloud-30-day-limit", "5.00", "8"),
        ] {
            let refused = await set(rig, key, raised)
            XCTAssertEqual(refused.code, .needsConfirm, key)
            XCTAssertTrue(refused.message.contains("$\(current)"), refused.message)
            XCTAssertTrue(refused.message.contains("$\(String(format: "%.2f", Double(raised)!))"), refused.message)
            let unchanged = try await appRows(rig)
            XCTAssertEqual(unchanged[key], current)

            let applied = await set(rig, key, raised, confirm: true)
            XCTAssertTrue(applied.ok, applied.message)
            let lowered = await set(rig, key, "0.10")
            XCTAssertTrue(lowered.ok, "lowering a limit needs no confirm: \(lowered.message)")
            let same = await set(rig, key, "0.1")
            XCTAssertTrue(same.ok, "keeping a limit needs no confirm: \(same.message)")
            let rows = try await appRows(rig)
            XCTAssertEqual(rows[key], "0.10")
        }
        let other = await set(rig, "kept-limit", "3")
        XCTAssertTrue(other.ok, other.message)
        let rows = try await appRows(rig)
        XCTAssertEqual(rows["cloud-window-limit"], "0.10", "another setting never resets a spending limit")
        XCTAssertEqual(rows["cloud-30-day-limit"], "0.10")
    }

    func testSwitchingTranscriptionToCloudNeedsConfirmAndASetUpAccount() async throws {
        let rig = try await makeRig("ctl-app-cloud")
        let refused = await set(rig, "transcription", "cloud")
        XCTAssertEqual(refused.code, .needsConfirm)
        XCTAssertTrue(refused.message.contains("parakeet") && refused.message.contains("cloud"), refused.message)
        var rows = try await appRows(rig)
        XCTAssertEqual(rows["transcription"], "parakeet")

        let notSetUp = await set(rig, "transcription", "cloud", confirm: true)
        XCTAssertEqual(notSetUp.code, .failed)
        XCTAssertTrue(notSetUp.message.contains("not set up"), notSetUp.message)
        rows = try await appRows(rig)
        XCTAssertEqual(rows["transcription"], "parakeet")

        try writeCloudConfig(rig.model)
        let applied = await set(rig, "transcription", "cloud", confirm: true)
        XCTAssertTrue(applied.ok, applied.message)
        rows = try await appRows(rig)
        XCTAssertEqual(rows["transcription"], "cloud")
        let already = await set(rig, "transcription", "cloud")
        XCTAssertTrue(already.ok, "no switch, so no confirm: \(already.message)")

        let home = await set(rig, "transcription", "mac")
        XCTAssertTrue(home.ok, "leaving cloud needs no confirm: \(home.message)")
        rows = try await appRows(rig)
        XCTAssertEqual(rows["transcription"], "parakeet")
    }

    func testCohereIsRefusedUnlessTheSpeechDaemonReportsItInstalled() async throws {
        let rig = try await makeRig("ctl-app-cohere")
        rig.commands.managedAssetsForTesting = await assets(cohere: nil)
        let unreachable = await set(rig, "transcription", "cohere")
        XCTAssertEqual(unreachable.code, .failed)
        XCTAssertTrue(unreachable.message.contains("not installed"), unreachable.message)
        rig.commands.managedAssetsForTesting = await assets(cohere: "missing")
        let missing = await set(rig, "transcription", "cohere")
        XCTAssertEqual(missing.code, .failed)
        var rows = try await appRows(rig)
        XCTAssertEqual(rows["transcription"], "parakeet")

        rig.commands.managedAssetsForTesting = await assets(cohere: "installed")
        let installed = await set(rig, "transcription", "cohere")
        XCTAssertTrue(installed.ok, installed.message)
        rows = try await appRows(rig)
        XCTAssertEqual(rows["transcription"], "cohere")
        let parakeet = await set(rig, "transcription", "parakeet")
        XCTAssertTrue(parakeet.ok, parakeet.message)
    }

    func testAnAppSettingThatDoesNotSaveIsNotReportedAsSuccess() async throws {
        let name = WiltedMacTestPreferences.suiteName("ctl-drop")
        let preferences = try XCTUnwrap(DroppingDefaults(suiteName: name))
        let rig = try await makeRig("ctl-app-failed-save", preferences: preferences)
        preferences.droppedKey = WiltedMacModel.automationSettingsPreferenceKey
        let response = await set(rig, "remove-ads", "off")
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.code, .failed)
        let capLimit = await set(rig, "cloud-window-limit", "0.75", confirm: true)
        XCTAssertEqual(capLimit.code, .failed)
        let saved = WiltedMacModel.loadAutomationSettings(from: preferences)
        XCTAssertTrue(saved.removeAds)
    }

    /// A defaults store that silently drops the automation settings write, as a full disk would.
    private final class DroppingDefaults: UserDefaults {
        var droppedKey: String?

        override func set(_ value: Any?, forKey defaultName: String) {
            if defaultName == droppedKey { return }
            super.set(value, forKey: defaultName)
        }
    }
}
