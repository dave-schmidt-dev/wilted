import CoreText
import CryptoKit
import SwiftUI
import UIKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// The phone's optional reading face: the pinned bundle, app-local registration,
/// the injected preference, the UIKit Dynamic Type reference, and real narrow
/// transcript and Notebook renders at the largest accessibility category.
@MainActor
final class WiltedReadingFontTests: XCTestCase {
    private let pinnedSHA256 = "32f5840fb2bf844bdabafe372591ddfb9286e98117f5b21950aaf54ea856919a"
    private let sample = "The quick brown fox reads every saved transcript and notebook excerpt."

    override func setUp() async throws {
        await HostedAccessibility.prepare()
    }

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
                      "the app must make its bundled face available at launch")
        let font = UIFont(name: WiltedTheme.ReadingFont.bundledPostScriptName, size: 12)
        XCTAssertNotNil(font, "CoreText must resolve the pinned PostScript name")
        XCTAssertEqual(font?.familyName, "OpenDyslexic")
    }

    // MARK: - The preference

    func testThePreferenceDefaultsToSystemAndSurvivesARelaunchThroughASecondStore() {
        let suite = "wilted-reading-font-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Unable to open a preferences suite for the test")
        }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = LibrarySettingsStore(defaults: defaults)
        XCTAssertEqual(first.readingFont, .system, "the phone default changes nothing")
        first.readingFont = .openDyslexic

        XCTAssertEqual(LibrarySettingsStore(defaults: defaults).readingFont, .openDyslexic,
                       "a second store is the relaunch")

        defaults.set("a-face-from-a-later-build", forKey: LibrarySettingsStore.readingFontKey)
        XCTAssertEqual(LibrarySettingsStore(defaults: defaults).readingFont, .system,
                       "an unreadable stored face keeps the platform font")
    }

    // MARK: - Dynamic Type composition

    func testTheCustomBaseIsCategoryIndependentRatherThanTheEnlargedPreferredBody() {
        let huge = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let metrics = UIFontMetrics(forTextStyle: .body)
        let preferred = UIFont.preferredFont(forTextStyle: .body, compatibleWith: huge).pointSize
        let unscaledReference = metrics.scaledValue(
            for: WiltedTheme.readingDesignBodyPointSize, compatibleWith: huge)
        let doubleScaled = metrics.scaledValue(for: preferred, compatibleWith: huge)

        XCTAssertEqual(WiltedTheme.readingDesignBodyPointSize,
                       UIFontMetrics(forTextStyle: .body).scaledValue(
                        for: 17, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)),
                       accuracy: 0.5, "the design size is the default-category body size")
        XCTAssertGreaterThan(unscaledReference, WiltedTheme.readingDesignBodyPointSize * 2)
        XCTAssertGreaterThan(doubleScaled, unscaledReference * 2.5,
                             "using the already enlarged preferred size as a custom base double-scales it")
    }

    func testTheReadingFaceScalesOnceThroughDynamicTypeAndTheAppScale() throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        for category in [
            UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge
        ] {
            for scale in [WiltedTheme.TextScale.standard, .largest] {
                let measured = try measuredHeights(scale: scale, category: category)
                XCTAssertEqual(measured.actual, measured.fixed, accuracy: 3,
                               "\(scale.rawValue)/\(category.rawValue): SwiftUI's relative custom face "
                               + "must resolve to the UIFontMetrics size")
                XCTAssertGreaterThan(measured.actual, 0)
            }
        }

        let small = try measuredHeights(scale: .standard, category: .large)
        let large = try measuredHeights(scale: .standard, category: .accessibilityExtraExtraExtraLarge)
        XCTAssertGreaterThan(large.actual, small.actual * 2,
                             "the face must follow the real UIKit category")
        let scaled = try measuredHeights(scale: .largest, category: .large)
        XCTAssertGreaterThan(scaled.actual, small.actual * 1.25,
                             "the app text scale must still compound with the platform size")
    }

    /// A regression that would fail if production asked for
    /// `UIFont.preferredFont(...).pointSize` and used that as the custom base.
    func testTheRenderedFaceDoesNotUseADoubleScaledPreferredBodyAtMaximumCategory() throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let category = UIContentSizeCategory.accessibilityExtraExtraExtraLarge
        let measured = try measuredHeights(scale: .standard, category: category)
        let huge = UITraitCollection(preferredContentSizeCategory: category)
        let expected = UIFontMetrics(forTextStyle: .body).scaledValue(
            for: WiltedTheme.readingDesignBodyPointSize, compatibleWith: huge)
        let doubleScaled = UIFontMetrics(forTextStyle: .body).scaledValue(
            for: UIFont.preferredFont(forTextStyle: .body, compatibleWith: huge).pointSize,
            compatibleWith: huge)

        let doubleHeight = try hostedHeight(
            Text("H")
                .font(.custom(WiltedTheme.ReadingFont.bundledPostScriptName, fixedSize: doubleScaled))
                .accessibilityIdentifier("double-scaled-reference"),
            category: category)
        XCTAssertLessThan(measured.actual, doubleHeight * 0.6,
                          "rendered \(measured.actual) is too tall for the \(expected)pt unscaled base; "
                          + "the \(doubleScaled)pt double-scaled base would be \(doubleHeight)")
    }

    // MARK: - The default path is unchanged

    func testTheSystemReadingFontDrawsExactlyWhatTheBodyFontDrewBeforeTheChoice() throws {
        let content = Text(sample)
            .foregroundStyle(.black)
            .padding(12)
            .frame(width: 360, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        let previous = try render(content.wiltedFont(.body))
        let reading = try render(content.wiltedReadingFont().environment(\.wiltedReadingFont, .system))
        XCTAssertLessThan(differingPixelFraction(previous, reading), 0.0001,
                          "the default reading choice must not repaint existing text")
    }

    func testOpenDyslexicChangesThePaintedTextAndKeepsTheAppScale() throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let system = try renderReadingText(font: .system)
        let custom = try renderReadingText(font: .openDyslexic)
        let largest = try renderReadingText(font: .openDyslexic, scale: .largest)
        XCTAssertGreaterThan(differingPixelFraction(system, custom), 0.01,
                             "choosing OpenDyslexic must visibly replace the glyphs")
        XCTAssertGreaterThan(largest.size.height, custom.size.height * 1.25,
                             "the custom face grows with the app scale")
        let attachment = XCTAttachment(image: custom)
        attachment.name = "iphone-reading-font-transcript-light"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Real narrow reading layouts

    func testLongCueAndProseRenderWholeAt320PointsAndTheLargestAccessibilitySize() throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let longText = (1...8).map {
            "Sentence \($0) is a long transcript line that must wrap instead of being clipped at a narrow width."
        }.joined(separator: " ")
        let id = try ItemID(rawValue: "reading-font-episode")
        let revision = try RevisionID(rawValue: "reading-font-revision")
        let cueTranscript = try LibraryTranscript(
            entryID: id, revisionID: revision,
            cues: [.init(start: 0, end: 30, text: longText)])
        let cueHost = HostedView(
            LibraryTranscriptView(transcript: cueTranscript, position: 5, height: 1_600)
                .environment(\.wiltedReadingFont, .openDyslexic)
                .environment(\.wiltedTextScale, .largest),
            size: CGSize(width: 320, height: 1_700),
            contentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let cue = try XCTUnwrap(cueHost.element("wilted-library-transcript-cue-0"))
        XCTAssertTrue(cue.traits.contains(.selected), "the current cue also exposes selection without color")
        XCTAssertTrue(cue.label?.contains("Sentence 1") == true, cue.label ?? "")
        XCTAssertTrue(cue.label?.contains("Sentence 8") == true, cue.label ?? "")
        XCTAssertGreaterThan(cue.frame.height, 300, "eight wide lines must take real vertical room")
        attach(cueHost.window, name: "iphone-reading-font-cue-320-largest")

        let proseTranscript = try LibraryTranscript(
            entryID: id, revisionID: revision, plainText: longText)
        let proseHost = HostedView(
            ScrollView { LibraryTranscriptView(transcript: proseTranscript, height: 360) }
                .environment(\.wiltedReadingFont, .openDyslexic)
                .environment(\.wiltedTextScale, .largest),
            size: CGSize(width: 320, height: 1_700),
            contentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let prose = try XCTUnwrap(proseHost.element("wilted-library-transcript-text"))
        XCTAssertTrue(prose.label?.contains("Sentence 1") == true, prose.label ?? "")
        XCTAssertTrue(prose.label?.contains("Sentence 8") == true, prose.label ?? "")
        XCTAssertGreaterThan(prose.frame.height, proseHost.window.bounds.height,
                             "long prose must extend into the detail screen’s scrollable content")
        attach(proseHost.window, name: "iphone-reading-font-prose-320-largest")
    }

    func testLongNotebookExcerptAndDraftGrowAtTheLargestAccessibilitySize() throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let fixture = try LibraryViewFixture(writableNotebook: true)
        defer { fixture.tearDown() }
        fixture.model.notebookPhoneState.bind(
            ownerToken: "owner-a", deviceID: "phone", generation: 0, reviewHold: false)
        let excerpt = (1...8).map {
            "Excerpt line \($0): a long saved transcript moment that must wrap inside the card."
        }.joined(separator: "\n")
        let note = (1...8).map {
            "Draft note line \($0): what I want to remember from this episode."
        }.joined(separator: "\n")
        let entry = try LibraryNotebookEntry(
            id: try ItemID(rawValue: "reading-font-notebook"),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            sourceItemID: try ItemID(rawValue: "reading-font-episode"),
            sourceRevision: try RevisionID(rawValue: "reading-font-revision"),
            sourceTitle: "A saved episode", sourceURL: try XCTUnwrap(URL(string: "https://example.test/episode")),
            startSeconds: 30, endSeconds: 60, textExcerpt: excerpt, note: note, capturedOn: .iphone)
        XCTAssertTrue(fixture.model.notebookPhoneState.store(entry))

        let settings = LibrarySettingsStore(defaults: fixture.defaults)
        settings.readingFont = .openDyslexic
        settings.textScale = .largest
        let host = HostedView(
            LibraryNotebookView(model: fixture.model, player: fixture.makePlayer())
                .environment(\.wiltedReadingFont, settings.readingFont)
                .environment(\.wiltedTextScale, settings.textScale),
            size: CGSize(width: 390, height: 2_400),
            contentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let excerptElement = try XCTUnwrap(
            host.element("wilted-notebook-excerpt-\(entry.id.rawValue)"))
        XCTAssertTrue(excerptElement.label?.contains("Excerpt line 8") == true, excerptElement.label ?? "")
        XCTAssertGreaterThan(excerptElement.frame.height, 300,
                             "the excerpt must grow instead of clipping at the largest category")
        let noteElement = try XCTUnwrap(host.element("wilted-notebook-note-\(entry.id.rawValue)"))
        XCTAssertEqual(noteElement.value, note, "the editable draft keeps the whole note")
        XCTAssertGreaterThan(noteElement.frame.height, 300,
                             "the five-line editor must accommodate the enlarged font")
        attach(host.window, name: "iphone-reading-font-notebook-390-largest")
    }

    // MARK: - Settings and propagation

    func testSettingsOffersBothFacesWithTheLicenceNoticeAndAppliesTheChoice() throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }
        let settings = LibrarySettingsStore(defaults: fixture.defaults)
        let host = HostedView(
            LibrarySettingsView(settings: settings, model: fixture.model, playingID: nil, onDone: {}),
            size: CGSize(width: 390, height: 2_400))
        let custom = try XCTUnwrap(host.element("wilted-library-settings-reading-font-openDyslexic"))
        XCTAssertEqual(custom.label, "Reading font, OpenDyslexic")
        XCTAssertTrue(custom.activate())
        host.settle()
        XCTAssertEqual(settings.readingFont, .openDyslexic)
        XCTAssertEqual(LibrarySettingsStore(defaults: fixture.defaults).readingFont, .openDyslexic)
        XCTAssertNotNil(host.element("wilted-library-settings-reading-font-notice"))
        let selected = try XCTUnwrap(host.element("wilted-library-settings-reading-font-openDyslexic"))
        XCTAssertTrue(selected.traits.contains(.selected))
        attach(host.window, name: "iphone-reading-font-settings-openDyslexic")
    }

    func testEveryPhoneReadingSurfaceAndSheetOptsIntoTheReaderChoice() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        for path in [
            "Shared/WiltedSurfaces.swift",
            "WiltediOS/Library/LibraryTranscriptView.swift",
            "WiltediOS/Library/LibraryNotebookViews.swift",
        ] {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(source.contains(".wiltedReadingFont()"), "\(path) must opt into the reading face")
        }
        let list = try String(
            contentsOf: root.appendingPathComponent("WiltediOS/Library/LibraryListView.swift"), encoding: .utf8)
        XCTAssertEqual(list.components(separatedBy: ".environment(\\.wiltedReadingFont, settings.readingFont)").count - 1, 5,
                       "the phone root and every sheet must publish the chosen face")
        let app = try String(
            contentsOf: root.appendingPathComponent("WiltediOS/WiltediOSApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("WiltedReadingFontRegistry.registerBundledFont()"),
                      "the phone app must register its bundled face at launch")
        let settings = try String(
            contentsOf: root.appendingPathComponent("WiltediOS/Library/LibrarySettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("\"wilted-library-settings-reading-font\""))
        XCTAssertTrue(settings.contains("\"wilted-library-settings-reading-font-notice\""))
    }

    // MARK: - Rendering helpers

    private struct MeasuredHeights {
        let actual: CGFloat
        let fixed: CGFloat
    }

    private func measuredHeights(
        scale: WiltedTheme.TextScale, category: UIContentSizeCategory
    ) throws -> MeasuredHeights {
        let design = WiltedTheme.scaled(WiltedTheme.readingDesignBodyPointSize, scale: scale)
        let expected = UIFontMetrics(forTextStyle: .body).scaledValue(
            for: design, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        let content = VStack(spacing: 8) {
            Text("H")
                .wiltedReadingFont()
                .environment(\.wiltedTextScale, scale)
                .environment(\.wiltedReadingFont, .openDyslexic)
                .accessibilityIdentifier("actual-reference")
            Text("H")
                .font(.custom(WiltedTheme.ReadingFont.bundledPostScriptName, fixedSize: expected))
                .accessibilityIdentifier("fixed-reference")
        }
        .frame(width: 360, alignment: .leading)
        let host = HostedView(
            content, size: CGSize(width: 360, height: 500), contentSizeCategory: category)
        let actual = try XCTUnwrap(host.element("actual-reference")).frame.height
        let fixed = try XCTUnwrap(host.element("fixed-reference")).frame.height
        return MeasuredHeights(actual: actual, fixed: fixed)
    }

    private func hostedHeight<V: View>(_ view: V, category: UIContentSizeCategory) throws -> CGFloat {
        let host = HostedView(
            view.frame(width: 360, alignment: .leading),
            size: CGSize(width: 360, height: 500), contentSizeCategory: category)
        return try XCTUnwrap(host.element("double-scaled-reference")).frame.height
    }

    private func readingText(
        font: WiltedTheme.ReadingFont, scale: WiltedTheme.TextScale = .standard
    ) -> some View {
        Text(sample)
            .wiltedReadingFont()
            .environment(\.wiltedReadingFont, font)
            .environment(\.wiltedTextScale, scale)
            .foregroundStyle(.black)
            .padding(12)
            .frame(width: 360, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func renderReadingText(
        font: WiltedTheme.ReadingFont, scale: WiltedTheme.TextScale = .standard
    ) throws -> UIImage {
        try render(readingText(font: font, scale: scale))
    }

    private func render<V: View>(_ view: V) throws -> UIImage {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .light))
        renderer.scale = 2
        return try XCTUnwrap(renderer.uiImage)
    }

    private func differingPixelFraction(_ first: UIImage, _ second: UIImage) -> Double {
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

    private func rgbaBytes(_ image: UIImage) -> [UInt8]? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let address = buffer.baseAddress,
                  let context = CGContext(
                    data: address, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? pixels : nil
    }

    private func attach(_ window: UIWindow, name: String) {
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { context in window.layer.render(in: context.cgContext) }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
