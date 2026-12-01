import AppKit
import CoreText
import CryptoKit
import SwiftUI
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac

/// The Mac's optional reading face: the pinned bundle, app-local registration,
/// the persisted choice, and the real transcript and Notebook layouts that
/// consume it. The default path must stay byte-identical to the body font the
/// app drew before the choice existed.
@MainActor
final class WiltedReadingFontTests: XCTestCase {
    private let pinnedSHA256 = "32f5840fb2bf844bdabafe372591ddfb9286e98117f5b21950aaf54ea856919a"
    private let sample = "The quick brown fox reads every saved transcript and notebook excerpt."

    // MARK: - The pinned file

    func testTheApprovedFontAndItsLicenceShipInsideTheAppBundle() throws {
        let fontURL = try XCTUnwrap(
            WiltedReadingFontRegistry.bundledFontURL(),
            "OpenDyslexic-Regular.otf must be a resource of the app bundle")
        let digest = SHA256.hash(data: try Data(contentsOf: fontURL))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, pinnedSHA256, "the bundled face must be the approved upstream file")

        let licenceURL = try XCTUnwrap(
            Bundle.main.url(forResource: "OFL", withExtension: "txt")
                ?? Bundle.main.url(forResource: "OFL", withExtension: "txt", subdirectory: "Fonts"),
            "the matching OFL.txt must ship beside the face")
        let licence = try String(contentsOf: licenceURL, encoding: .utf8)
        XCTAssertTrue(licence.contains("SIL Open Font License"), licence)
        XCTAssertTrue(licence.contains("Reserved Font Name OpenDyslexic"), licence)
        XCTAssertTrue(licence.contains("Abbie Gonzalez"), licence)
    }

    func testTheBundleCarriesTheApprovedPostScriptAndFamilyNames() throws {
        let url = try XCTUnwrap(WiltedReadingFontRegistry.bundledFontURL())
        let descriptors = try XCTUnwrap(
            CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor])
        let descriptor = try XCTUnwrap(descriptors.first)
        let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        XCTAssertEqual(CTFontCopyPostScriptName(font) as String, "OpenDyslexic-Regular")
        XCTAssertEqual(CTFontCopyFamilyName(font) as String, "OpenDyslexic")
    }

    func testRegistrationMakesTheFaceAvailableToThisProcessOnly() {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont(),
                      "the app must register its bundled face at launch")
        let font = NSFont(name: WiltedTheme.ReadingFont.bundledPostScriptName, size: 12)
        XCTAssertNotNil(font, "CoreText must resolve the pinned PostScript name")
        XCTAssertEqual(font?.familyName, "OpenDyslexic")
    }

    // MARK: - The preference

    func testAnUntouchedPreferenceKeepsTheSystemFontAndSurvivesRelaunch() async {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let first = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("reading-font-prefs"),
            preferences: preferences)
        XCTAssertEqual(first.readingFont, .system, "the Mac default changes nothing")
        first.setReadingFont(.openDyslexic)

        let relaunched = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("reading-font-relaunch"),
            preferences: preferences)
        XCTAssertEqual(relaunched.readingFont, .openDyslexic)

        preferences.set("a-face-from-a-later-build", forKey: WiltedMacModel.readingFontPreferenceKey)
        XCTAssertEqual(WiltedMacModel.loadReadingFont(from: preferences), .system,
                       "an unreadable face falls back to the platform font")
        await first.close()
        await relaunched.close()
    }

    // MARK: - The default path is unchanged

    func testTheSystemReadingFontDrawsExactlyWhatTheBodyFontDrewBeforeTheChoice() throws {
        let content = Text(sample)
            .foregroundStyle(.black)
            .padding(12)
        let previous = try WiltedMacHeadless.render(content.wiltedFont(.body), size: CGSize(width: 700, height: 160))
        let reading = try WiltedMacHeadless.render(
            content.wiltedReadingFont().environment(\.wiltedReadingFont, .system),
            size: CGSize(width: 700, height: 160))
        XCTAssertLessThan(differingPixelFraction(previous, reading), 0.0001,
                          "the default reading choice must not repaint existing text")
    }

    func testOpenDyslexicActuallyChangesThePaintedTextAndKeepsTheAppScale() throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let standard = try renderReadingText(scale: .standard, font: .openDyslexic)
        let system = try renderReadingText(scale: .standard, font: .system)
        let largest = try renderReadingText(scale: .largest, font: .openDyslexic)

        XCTAssertGreaterThan(differingPixelFraction(system, standard), 0.01,
                             "choosing OpenDyslexic must visibly replace the glyphs")
        XCTAssertGreaterThan(differingPixelFraction(standard, largest), 0.01,
                             "the app text scale keeps applying to the reading face")

        let standardHeight = fittingHeight(of: readingText(scale: .standard, font: .openDyslexic))
        let largestHeight = fittingHeight(of: readingText(scale: .largest, font: .openDyslexic))
        XCTAssertGreaterThan(largestHeight, standardHeight * 1.25,
                             "the custom face grows with the app scale, not instead of it")
        XCTAssertGreaterThan(standardHeight, 0)
    }

    // MARK: - Real reading layouts

    func testThe800PointTranscriptShowsSelectedAndSearchedCuesInTheReadingFace() throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let cues = [
            WiltedTranscriptCueLine(id: 0, startSeconds: 0, text: "First line before the search."),
            WiltedTranscriptCueLine(id: 1, startSeconds: 12,
                text: "A selected cue keeps its reading font while the word transcript is highlighted for search."),
            WiltedTranscriptCueLine(id: 2, startSeconds: 30,
                text: "A third line after the selected cue, long enough to wrap at the compact rail width.")
        ]
        let content = WiltedSyncedTranscriptView(
            cues: cues, activeCueID: 1, selectedCueID: 1, highlightQuery: "transcript",
            identifier: "reading-font-transcript") { _ in }
            .environment(\.wiltedReadingFont, .openDyslexic)
            .environment(\.wiltedTextScale, .largest)
        let bitmap = try WiltedMacHeadless.render(content, size: CGSize(width: 800, height: 620))
        XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: bitmap), 8,
                             "the transcript must paint both the selection and the highlighted match")
        attach(bitmap, name: "mac-reading-font-transcript-800-largest")

        let system = try WiltedMacHeadless.render(
            WiltedSyncedTranscriptView(
                cues: cues, activeCueID: 1, selectedCueID: 1, highlightQuery: "transcript",
                identifier: "reading-font-transcript-system") { _ in }
                .environment(\.wiltedTextScale, .largest),
            size: CGSize(width: 800, height: 620))
        XCTAssertGreaterThan(differingPixelFraction(system, bitmap), 0.02,
                             "the shipped transcript must consume the reader's face")
    }

    func testLongNotebookExcerptAndMultilineDraftGrowAtTheLargestScale() async throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let excerpt = (1...12).map { "Excerpt line \($0): a long saved transcript moment with words that wrap." }
            .joined(separator: "\n")
        let note = (1...12).map { "Draft note line \($0): what I want to remember from this episode." }
            .joined(separator: "\n")
        let entry = try LibraryNotebookEntry(
            id: try ItemID(rawValue: "reading-font-entry"), createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            sourceItemID: try ItemID(rawValue: "episode"), sourceRevision: try RevisionID(rawValue: "revision"),
            sourceTitle: "A saved episode", sourceURL: try XCTUnwrap(URL(string: "https://example.test/episode")),
            startSeconds: 30, endSeconds: 60, textExcerpt: excerpt, note: note, capturedOn: .mac)
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"],
            stateDirectoryOverride: wiltedTemporaryDirectory("reading-font-notebook"),
            preferences: WiltedMacTestPreferences.ephemeral())
        func renderCard(_ entry: LibraryNotebookEntry) -> some View {
            WiltedMacNotebookView(model: model).clipCard(entry)
            .environment(\.wiltedReadingFont, .openDyslexic)
            .environment(\.wiltedTextScale, .largest)
            .padding(12)
            .frame(width: 800, alignment: .leading)
        }
        let card = renderCard(entry)
        var shortDraft = entry
        shortDraft.note = "Short note"
        XCTAssertGreaterThan(fittingHeight(of: card), fittingHeight(of: renderCard(shortDraft)),
                             "the multiline editor grows beyond the short note within its five-line cap")
        let excerptHeight = fittingHeight(of: Text(excerpt)
            .wiltedReadingFont()
            .environment(\.wiltedReadingFont, .openDyslexic)
            .environment(\.wiltedTextScale, .largest)
            .frame(width: 760, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true))
        XCTAssertGreaterThan(excerptHeight, 200,
                             "the whole twelve-line excerpt must occupy intrinsic height, not a clipped cap")
        let height = fittingHeight(of: card)
        XCTAssertGreaterThan(height, excerptHeight,
                             "the card must grow past the excerpt for its editable note")
        let bitmap = try WiltedMacHeadless.render(card, size: CGSize(width: 800, height: height))
        attach(bitmap, name: "mac-reading-font-notebook-long-800-largest")
        await model.close()
    }

    // MARK: - Settings and propagation

    func testAppearanceOffersBothFacesWithTheLicenceNotice() async throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"],
            stateDirectoryOverride: wiltedTemporaryDirectory("reading-font-settings"),
            preferences: WiltedMacTestPreferences.ephemeral())
        model.setReadingFont(.openDyslexic)
        let card = WiltedMacSettingsView(model: model).appearanceCard
        let text = try WiltedMacHeadless.recognizedText(card, size: CGSize(width: 800, height: 420))
            .joined(separator: " ")
        XCTAssertTrue(text.localizedCaseInsensitiveContains("Reading font"), text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("Dyslexic"), text)
        // The licence notice lives in the Appearance help popup.
        XCTAssertTrue(WiltedMacSettingsView(model: model).appearanceHelp.text.contains("SIL Open Font License"))
        let bitmap = try WiltedMacHeadless.render(card, size: CGSize(width: 800, height: 420))
        attach(bitmap, name: "mac-reading-font-settings-800-openDyslexic")
        await model.close()
    }

    func testEveryReadingSurfaceOptsIntoTheReaderChoice() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let paths = [
            "Shared/WiltedSurfaces.swift",
            "WiltedMac/Views/WiltedMacTranscriptPanels.swift",
            "WiltedMac/Views/WiltedMacEpisodeTranscriptSection.swift",
            "WiltedMac/Views/WiltedMacNotebookView.swift"
        ]
        for path in paths {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(source.contains(".wiltedReadingFont()"), "\(path) must opt into the reading face")
        }
        let macRoot = try String(
            contentsOf: root.appendingPathComponent("WiltedMac/Views/WiltedMacRootView.swift"), encoding: .utf8)
        XCTAssertTrue(macRoot.contains(".environment(\\.wiltedReadingFont, model.readingFont)"),
                      "the Mac root must publish the chosen face to every window")
        let app = try String(
            contentsOf: root.appendingPathComponent("WiltedMac/WiltedMacApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("WiltedReadingFontRegistry.registerBundledFont()"),
                      "the app must register its bundled face at launch")
        let settings = try String(
            contentsOf: root.appendingPathComponent("WiltedMac/Views/WiltedMacSettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("\"wilted-reading-font\""))
        XCTAssertTrue(settings.contains("\"wilted-appearance-help\""))
        XCTAssertTrue(settings.contains("OpenDyslexic by Abbie Gonzalez"))
    }

    // MARK: - Rendering helpers

    private func readingText(scale: WiltedTheme.TextScale, font: WiltedTheme.ReadingFont) -> some View {
        Text(sample)
            .wiltedReadingFont()
            .environment(\.wiltedTextScale, scale)
            .environment(\.wiltedReadingFont, font)
            .foregroundStyle(.black)
            .padding(12)
            .frame(width: 700, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func renderReadingText(
        scale: WiltedTheme.TextScale, font: WiltedTheme.ReadingFont
    ) throws -> NSBitmapImageRep {
        try WiltedMacHeadless.render(readingText(scale: scale, font: font), size: CGSize(width: 700, height: 180))
    }

    private func fittingHeight<V: View>(of view: V) -> CGFloat {
        let hosting = NSHostingView(rootView: view.fixedSize(horizontal: false, vertical: true))
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize.height
    }

    private func differingPixelFraction(_ first: NSBitmapImageRep, _ second: NSBitmapImageRep) -> Double {
        guard let a = rgbaBytes(first), let b = rgbaBytes(second), a.count == b.count, !a.isEmpty else {
            return 1
        }
        var different = 0
        for index in stride(from: 0, to: a.count, by: 4) where
            abs(Int(a[index]) - Int(b[index])) > 3
            || abs(Int(a[index + 1]) - Int(b[index + 1])) > 3
            || abs(Int(a[index + 2]) - Int(b[index + 2])) > 3
            || abs(Int(a[index + 3]) - Int(b[index + 3])) > 3 {
            different += 1
        }
        return Double(different) / Double(a.count / 4)
    }

    private func rgbaBytes(_ bitmap: NSBitmapImageRep) -> [UInt8]? {
        guard let image = bitmap.cgImage else { return nil }
        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let address = buffer.baseAddress,
                  let context = CGContext(
                    data: address, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? pixels : nil
    }

    private func attach(_ bitmap: NSBitmapImageRep, name: String) {
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
