import AppKit
import SwiftUI
import Vision
import XCTest
@testable import WiltedMac

/// A short window becomes the mini player; a taller one shows the selected destination again.
@MainActor
final class WiltedMacMiniPlayerTests: XCTestCase {
    func testOnlyAMeasuredShortWindowShowsTheMiniPlayer() {
        XCTAssertFalse(WiltedMacShellLayout.showsMiniPlayer(windowHeight: 0), "not measured yet")
        XCTAssertTrue(WiltedMacShellLayout.showsMiniPlayer(windowHeight: WiltedMacShellLayout.windowMinimumHeight()))
        XCTAssertTrue(WiltedMacShellLayout.showsMiniPlayer(windowHeight: WiltedMacShellLayout.miniPlayerHeight - 1))
        XCTAssertFalse(WiltedMacShellLayout.showsMiniPlayer(windowHeight: WiltedMacShellLayout.miniPlayerHeight))
    }

    func testTheShortestWindowShowsWhatIsPlayingAndATallOneShowsTheLarder() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        let article = try XCTUnwrap(model.articles.first)
        model.openNowPlaying(for: article)
        model.selectedNavigation = .larder
        XCTAssertTrue(model.hasCurrentPlayback)
        for scale in [WiltedTheme.TextScale.standard, .largest] {
            model.setTextScale(scale)
            let width = WiltedMacShellLayout.windowMinimumWidth(scale: scale)
            let short = try text(of: model, width: width, height: 110, name: "mini-\(scale)")
            let words = try XCTUnwrap(article.title.split(separator: " ").first).lowercased()
            XCTAssertTrue(short.lowercased().contains(words), "\(scale): the title shows: \(short)")
            XCTAssertFalse(short.contains("Restart"), "\(scale): only the simple controls: \(short)")
        }
        model.setTextScale(.standard)
        let before = model.playerSubjectID
        let below = try text(of: model, width: 576, height: 319, name: "mini-319")
        let above = try text(of: model, width: 576, height: 320, name: "task-320")
        XCTAssertNotEqual(below, above)
        XCTAssertEqual(model.playerSubjectID, before)
        let tall = try text(of: model, width: 900, height: 900, name: "tall")
        XCTAssertTrue(tall.contains("Ready") || tall.contains("queue yet"), "the destination is back: \(tall)")
    }

    private func text(of model: WiltedMacModel, width: CGFloat, height: CGFloat, name: String) throws -> String {
        let bitmap = try WiltedMacHeadless.render(
            WiltedMacRootView(model: model), size: CGSize(width: width, height: height))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }
}
