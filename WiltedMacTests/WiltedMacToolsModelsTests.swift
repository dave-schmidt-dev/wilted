import AppKit
import Foundation
import SwiftUI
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

    func testSettingsRendersFixtureBackedInventoryAndPrecisionLink() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"], suffix: "managed-assets-settings")
        let root = wiltedTemporaryDirectory("managed-assets-inventory")
        let paths = WiltedManagedAssetPaths(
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
        let assets = WiltedManagedAssets(paths: paths, transfer: UnusedTransfer())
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

        let hosted = WiltedMacHeadless.hosted(WiltedMacSettingsView(model: model, managedAssets: assets))
        defer { withExtendedLifetime(hosted.window) {} }
        let preparationText = try await visibleText(.preparing, model: model, hosted: hosted)
        for label in ["Transcription precision", "16-bit", "8-bit", "uses less memory", "Manage transcription model"] {
            XCTAssertTrue(preparationText.localizedCaseInsensitiveContains(label), preparationText)
        }
        XCTAssertEqual(model.automationSettings.transcriptionPrecision, .sixteenBit)

        let toolsText = try await visibleText(.toolsAndModels, model: model, hosted: hosted)
        for label in ["Tools & Models", "On this Mac", "Speech helper", "Parakeet transcription model", "Not downloaded"] {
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
