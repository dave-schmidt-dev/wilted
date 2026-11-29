import Combine
import SwiftUI
import UIKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// The phone's optional stronger palette: the frozen default values, the
/// platform and app signals, live environment invalidation, the real UIKit
/// Increase Contrast trait, and the narrow settings, transcript and player
/// surfaces that consume it.
@MainActor
final class WiltedHigherContrastTests: XCTestCase {
    private var fixture: LibraryViewFixture!
    private var scratch: URL!

    override func setUp() async throws {
        await HostedAccessibility.prepare()
        fixture = try LibraryViewFixture()
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("higher-contrast-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        fixture.tearDown()
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: - The palettes

    func testTheDefaultPaletteIsExactlyTheShippedValues() {
        XCTAssertEqual(WiltedTheme.darkHex, [
            .page: 0x0D110F, .card: 0x151B17, .primaryText: 0xECF2ED,
            .secondaryText: 0x92A398, .wiltedLeaf: 0x7FD48C, .progress: 0x4FB477,
            .steel: 0x26332C, .success: 0x6FCF97, .stale: 0xE8C468,
            .degraded: 0xE79A5C, .error: 0xF08585
        ])
        XCTAssertEqual(WiltedTheme.lightHex, [
            .page: 0xF4F7F3, .card: 0xFFFFFF, .primaryText: 0x141815,
            .secondaryText: 0x4F5D54, .wiltedLeaf: 0x4D6B22, .progress: 0x1E6F4C,
            .steel: 0xC3D2C7, .success: 0x1F6B3C, .stale: 0x7A5900,
            .degraded: 0x9A4B00, .error: 0xA93030
        ])
    }

    func testTheHigherPaletteClearsTheNumericTargetsInBothSchemes() {
        for scheme in [ColorScheme.light, .dark] {
            let label = scheme == .dark ? "dark" : "light"
            let page = WiltedTheme.hex(for: .page, scheme: scheme, contrast: .higher)
            let card = WiltedTheme.hex(for: .card, scheme: scheme, contrast: .higher)
            for token in [WiltedTheme.ColorToken.primaryText, .secondaryText] {
                let foreground = WiltedTheme.hex(for: token, scheme: scheme, contrast: .higher)
                XCTAssertGreaterThanOrEqual(
                    WiltedTheme.contrastRatio(foreground, page), 7.0,
                    "\(label) \(token) on page must clear 7:1")
                XCTAssertGreaterThanOrEqual(
                    WiltedTheme.contrastRatio(foreground, card), 7.0,
                    "\(label) \(token) on card must clear 7:1")
            }
            let steel = WiltedTheme.hex(for: .steel, scheme: scheme, contrast: .higher)
            XCTAssertGreaterThanOrEqual(WiltedTheme.contrastRatio(steel, page), 3.0)
            XCTAssertGreaterThanOrEqual(WiltedTheme.contrastRatio(steel, card), 3.0)
            for token in [WiltedTheme.ColorToken.wiltedLeaf, .progress, .success, .stale, .degraded, .error] {
                XCTAssertGreaterThanOrEqual(
                    WiltedTheme.contrastRatio(
                        WiltedTheme.hex(for: token, scheme: scheme, contrast: .higher), page), 4.5)
            }
        }
    }

    func testRenderedHigherContrastTextAndBoundariesMeetTheirTargets() throws {
        for scheme in [ColorScheme.light, .dark] {
            for text in [WiltedTheme.ColorToken.primaryText, .secondaryText] {
                for surface in [WiltedTheme.ColorToken.page, .card] {
                    let rendered = try renderedTextContrast(text, on: surface, scheme: scheme)
                    XCTAssertLessThanOrEqual(
                        hexDistance(rendered.hex, WiltedTheme.hex(
                            for: text, scheme: scheme, contrast: .higher)), 5,
                        "\(text) must paint its own token in \(scheme)")
                    XCTAssertGreaterThanOrEqual(
                        rendered.ratio, 7.0,
                        "rendered \(text) on \(surface) must clear 7:1 in \(scheme)")
                }
            }
            for surface in [WiltedTheme.ColorToken.page, .card] {
                let rendered = try renderedSwatchContrast(.steel, on: surface, scheme: scheme)
                XCTAssertLessThanOrEqual(
                    hexDistance(rendered.hex, WiltedTheme.hex(
                        for: .steel, scheme: scheme, contrast: .higher)), 5)
                XCTAssertGreaterThanOrEqual(
                    rendered.ratio, 3.0,
                    "the rendered card boundary must clear 3:1 on \(surface) in \(scheme)")
            }
        }
    }

    func testSystemAndAppSignalsSelectTheSamePalette() {
        XCTAssertTrue(WiltedTheme.allowsIncreasedContrast, "the phone follows the reviewed palette")
        for preference in WiltedTheme.Contrast.allCases {
            for system in [ColorSchemeContrast.standard, .increased] {
                let selected = WiltedTheme.effectiveContrast(preference: preference, system: system)
                XCTAssertEqual(selected, preference == .higher || system == .increased ? .higher : .system)
            }
        }
        XCTAssertEqual(
            WiltedTheme.effectiveContrast(
                preference: .higher, system: .higher, allowsIncreasedContrast: false),
            .system, "the Watch remote stays on the original tokens this release")
    }

    func testDynamicColorsResolveAgainstTheEnvironment() {
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        XCTAssertEqual(
            WiltedTheme.color(.card, scheme: .light).resolve(in: environment),
            WiltedTheme.resolvedColor(.card, scheme: .light, contrast: .system, in: environment))
        environment.wiltedSystemContrast = .higher
        XCTAssertEqual(
            WiltedTheme.color(.card, scheme: .light).resolve(in: environment),
            WiltedTheme.resolvedColor(.card, scheme: .light, contrast: .higher, in: environment))
        environment.wiltedSystemContrast = .system
        environment.wiltedContrast = .higher
        XCTAssertEqual(
            WiltedTheme.color(.card).resolve(in: environment),
            WiltedTheme.resolvedColor(.card, scheme: .light, contrast: .higher, in: environment))
    }

    // MARK: - The real UIKit trait

    func testTheUIKitIncreaseContrastTraitSelectsTheHigherPalette() throws {
        let standard = HostedView(
            ContrastProbe(), size: CGSize(width: 160, height: 120))
        let standardElement = try XCTUnwrap(standard.element("contrast-probe"))
        XCTAssertEqual(standardElement.value, "standard-system")
        XCTAssertEqual(
            sampleCenter(of: image(of: standard.window)),
            WiltedTheme.hex(for: .page, scheme: .light))

        let increased = HostedView(
            ContrastProbe(), size: CGSize(width: 160, height: 120), accessibilityContrast: .high,
            systemContrast: nil)
        XCTAssertEqual(increased.controller.traitCollection.accessibilityContrast, .high,
                       "the hosted controller must actually carry the UIKit trait")
        let increasedElement = try XCTUnwrap(increased.element("contrast-probe"))
        XCTAssertEqual(increasedElement.value, "increased-system")
        XCTAssertEqual(
            sampleCenter(of: image(of: increased.window)),
            WiltedTheme.hex(for: .page, scheme: .light, contrast: .higher),
            "the real UIKit trait must reach the SwiftUI environment and the palette")
        attach(increased.window, name: "iphone-higher-contrast-uikit-trait")
    }

    func testPreferenceUpdatesTheWindowTraitAndRepaintsWithoutReplacingTheHost() throws {
        let harness = PhoneContrastHarness()
        let swatch = PhoneLiveContrastHost(harness: harness, scheme: .light)
            .frame(width: 160, height: 120)
        let hosted = HostedView(
            swatch, size: CGSize(width: 160, height: 120), systemContrast: nil)
        let before = sampleCenter(of: image(of: hosted.window))
        harness.contrast = .higher
        hosted.settle()
        let after = sampleCenter(of: image(of: hosted.window))
        XCTAssertEqual(before, WiltedTheme.hex(for: .page, scheme: .light))
        XCTAssertEqual(hosted.controller.traitCollection.accessibilityContrast, .high,
                       "the preference must update the containing window's real UIKit trait")
        XCTAssertEqual(after, WiltedTheme.hex(for: .page, scheme: .light, contrast: .higher),
                       "the fixed color token must repaint from the inherited contrast trait")

        // Simulate macOS/iOS Increase Contrast changing while Wilted's own
        // override is active. Removing that override must reveal the platform
        // trait rather than force the System palette.
        hosted.controller.traitOverrides.accessibilityContrast = .high
        harness.contrast = .system
        hosted.settle()
        XCTAssertEqual(hosted.controller.traitCollection.accessibilityContrast, .high,
                       "System restores the inherited Increase Contrast trait")
        XCTAssertEqual(sampleCenter(of: image(of: hosted.window)), after,
                       "System follows inherited Increase Contrast")

        hosted.controller.traitOverrides.accessibilityContrast = .normal
        hosted.settle()
        XCTAssertEqual(hosted.controller.traitCollection.accessibilityContrast, .normal)
        XCTAssertEqual(sampleCenter(of: image(of: hosted.window)), before,
                       "System restores the original platform palette when Increase Contrast is off")
    }

    // MARK: - Preference and Settings

    func testThePreferenceDefaultsToSystemAndSurvivesARelaunchThroughASecondStore() {
        let suite = "wilted-higher-contrast-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("Unable to open a preferences suite for the test")
        }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = LibrarySettingsStore(defaults: defaults)
        XCTAssertEqual(first.contrast, .system, "the phone default changes nothing")
        first.contrast = .higher
        XCTAssertEqual(LibrarySettingsStore(defaults: defaults).contrast, .higher,
                       "a second store is the relaunch")

        defaults.set("a-palette-from-a-later-build", forKey: LibrarySettingsStore.contrastKey)
        XCTAssertEqual(LibrarySettingsStore(defaults: defaults).contrast, .system,
                       "an unreadable stored choice follows the platform")
    }

    func testSettingsOffersBothChoicesAndRepaintsThe390PointSheet() throws {
        let settings = LibrarySettingsStore(defaults: fixture.defaults)
        let hosted = HostedView(
            LiveSettingsHost(settings: settings, model: fixture.model),
            size: CGSize(width: 390, height: 2_400),
            systemContrast: nil)
        hosted.settle()
        let standard = image(of: hosted.window)
        XCTAssertEqual(hosted.controller.traitCollection.accessibilityContrast, .normal)

        let higher = try XCTUnwrap(hosted.element("wilted-library-settings-contrast-higher"))
        XCTAssertTrue(higher.activate())
        hosted.settle()
        XCTAssertEqual(settings.contrast, .higher)
        XCTAssertEqual(LibrarySettingsStore(defaults: fixture.defaults).contrast, .higher)
        XCTAssertEqual(hosted.controller.traitCollection.accessibilityContrast, .high,
                       "a selection in Settings must update the app window trait")
        XCTAssertTrue(try XCTUnwrap(
            hosted.element("wilted-library-settings-contrast-higher")).traits.contains(.selected))
        XCTAssertNotNil(hosted.element("wilted-library-settings-contrast-notice"))
        let changed = image(of: hosted.window)
        XCTAssertGreaterThan(
            differingPixelFraction(standard, changed), 0.03,
            "the settings sheet must repaint when Higher is selected")
        attach(hosted.window, name: "iphone-higher-contrast-settings-390")
    }

    // MARK: - Real narrow reading layouts

    func testThe320PointTranscriptAtTheLargestAccessibilitySizeUsesHigherContrast() throws {
        let longText = (1...8).map {
            "Sentence \($0) is a long transcript line that must wrap instead of being clipped at a narrow width."
        }.joined(separator: " ")
        let id = try ItemID(rawValue: "higher-contrast-episode")
        let revision = try RevisionID(rawValue: "higher-contrast-revision")
        let transcript = try LibraryTranscript(
            entryID: id, revisionID: revision, cues: [.init(start: 0, end: 30, text: longText)])
        let host = HostedView(
            LibraryTranscriptView(transcript: transcript, position: 5, height: 1_600)
                .environment(\.wiltedContrast, .higher)
                .environment(\.wiltedTextScale, .largest),
            size: CGSize(width: 320, height: 1_700),
            contentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let cue = try XCTUnwrap(host.element("wilted-library-transcript-cue-0"))
        XCTAssertTrue(cue.label?.contains("Sentence 1") == true, cue.label ?? "")
        XCTAssertTrue(cue.label?.contains("Sentence 8") == true, cue.label ?? "")
        XCTAssertGreaterThan(cue.frame.height, 300, "the long cue must wrap, not clip")
        attach(host.window, name: "iphone-higher-contrast-transcript-320-largest")
    }

    // MARK: - The player and the default path

    func testThePlayerUsesHigherContrastAndTheDefaultIsUnchanged() throws {
        let player = fixture.makePlayer()
        let item = LibraryPlayer.Item(
            entryID: fixture.id("contrast"), title: "Quiet Machines", showTitle: "Field Notes",
            fileURL: scratch.appendingPathComponent("quiet.m4a"), artworkURL: nil)
        XCTAssertTrue(player.start(item, autoplay: false))

        let standard = HostedView(LibraryPlayerView(player: player, onClose: {}))
        standard.settle(0.6)
        let standardImage = image(of: standard.window)
        XCTAssertGreaterThan(distinctColorCount(in: standardImage), 8, "the player drew")

        let explicitSystem = HostedView(
            LibraryPlayerView(player: player, onClose: {})
                .environment(\.wiltedContrast, .system))
        explicitSystem.settle(0.6)
        XCTAssertLessThan(
            differingPixelFraction(standardImage, image(of: explicitSystem.window)), 0.0001,
            "an absent setting must draw the player exactly as System does")

        let higher = HostedView(
            LibraryPlayerView(player: player, onClose: {})
                .environment(\.wiltedContrast, .higher))
        higher.settle(0.6)
        let higherImage = image(of: higher.window)
        XCTAssertGreaterThan(
            differingPixelFraction(standardImage, higherImage), 0.02,
            "the player must consume the stronger palette")
        attach(higher.window, name: "iphone-higher-contrast-player-light")
    }

    func testTheDefaultPalettePaintsExactlyAsTheFixedColorsDid() throws {
        for scheme in [ColorScheme.light, .dark] {
            let themed = PhonePaletteReference(scheme: scheme, usesTheme: true)
            let fixed = PhonePaletteReference(scheme: scheme, usesTheme: false)
            let size = CGSize(width: 320, height: 180)
            let themedImage = try render(themed, size: size)
            let fixedImage = try render(fixed, size: size)
            XCTAssertLessThan(
                differingPixelFraction(themedImage, fixedImage), 0.0001,
                "an untouched setting must draw the exact colors this app shipped")
        }
    }

    func testThePhoneRootAndEverySheetPublishTheChoice() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let list = try String(
            contentsOf: root.appendingPathComponent("WiltediOS/Library/LibraryListView.swift"),
            encoding: .utf8)
        XCTAssertEqual(
            list.components(separatedBy: ".environment(\\.wiltedContrast, settings.contrast)").count - 1, 5,
            "the phone root and every sheet must publish the chosen palette")
        let settings = try String(
            contentsOf: root.appendingPathComponent("WiltediOS/Library/LibrarySettingsView.swift"),
            encoding: .utf8)
        XCTAssertTrue(settings.contains("\"wilted-library-settings-contrast\""))
        XCTAssertTrue(settings.contains("\"wilted-library-settings-contrast-notice\""))
    }

    func testTheWatchKeepsTheOriginalTokens() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let watchSources = try FileManager.default
            .contentsOfDirectory(at: root.appendingPathComponent("WiltedWatch"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(watchSources.isEmpty)
        for source in watchSources {
            let text = try String(contentsOf: source, encoding: .utf8)
            XCTAssertFalse(text.contains("wiltedContrast"), "\(source.lastPathComponent) must not opt into Higher")
            XCTAssertFalse(text.contains("WiltedTheme.Contrast"), "\(source.lastPathComponent) must stay pinned")
        }
    }

    // MARK: - Helpers

    private struct RenderedContrast {
        let hex: UInt32
        let ratio: Double
    }

    private func renderedTextContrast(
        _ text: WiltedTheme.ColorToken, on surface: WiltedTheme.ColorToken, scheme: ColorScheme
    ) throws -> RenderedContrast {
        let background = WiltedTheme.hex(for: surface, scheme: scheme, contrast: .higher)
        let view = ZStack {
            Rectangle().fill(WiltedTheme.color(surface, scheme: scheme))
            Text("H")
                .font(.system(size: 64, weight: .black))
                .foregroundStyle(WiltedTheme.color(text, scheme: scheme))
        }
        .environment(\.wiltedContrast, .higher)
        let image = try render(view, size: CGSize(width: 160, height: 100))
        guard let pixels = rgbaBytes(image) else { return RenderedContrast(hex: background, ratio: 1) }
        var strongest = RenderedContrast(hex: background, ratio: 1)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let pixel = (UInt32(pixels[index]) << 16) | (UInt32(pixels[index + 1]) << 8)
                | UInt32(pixels[index + 2])
            let ratio = WiltedTheme.contrastRatio(pixel, background)
            if ratio > strongest.ratio { strongest = RenderedContrast(hex: pixel, ratio: ratio) }
        }
        return strongest
    }

    private func renderedSwatchContrast(
        _ token: WiltedTheme.ColorToken, on surface: WiltedTheme.ColorToken, scheme: ColorScheme
    ) throws -> RenderedContrast {
        let view = ZStack {
            Rectangle().fill(WiltedTheme.color(surface, scheme: scheme))
            Rectangle().fill(WiltedTheme.color(token, scheme: scheme))
                .frame(width: 50, height: 50)
        }
        .environment(\.wiltedContrast, .higher)
        let image = try render(view, size: CGSize(width: 160, height: 100))
        guard let pixels = rgbaBytes(image), let cg = image.cgImage else {
            return RenderedContrast(hex: 0, ratio: 0)
        }
        let width = cg.width
        let center = ((cg.height / 2) * width + width / 2) * 4
        let corner = 4
        let centerHex = (UInt32(pixels[center]) << 16) | (UInt32(pixels[center + 1]) << 8)
            | UInt32(pixels[center + 2])
        let cornerHex = (UInt32(pixels[corner]) << 16) | (UInt32(pixels[corner + 1]) << 8)
            | UInt32(pixels[corner + 2])
        return RenderedContrast(
            hex: centerHex, ratio: WiltedTheme.contrastRatio(centerHex, cornerHex))
    }

    private func hexDistance(_ first: UInt32, _ second: UInt32) -> Int {
        [16, 8, 0].reduce(0) { distance, shift in
            max(distance, abs(Int((first >> UInt32(shift)) & 0xFF)
                - Int((second >> UInt32(shift)) & 0xFF)))
        }
    }

    private func render<V: View>(_ view: V, size: CGSize) throws -> UIImage {
        let renderer = ImageRenderer(
            content: view
                .environment(\.colorScheme, .light)
                .environment(\.wiltedSystemContrast, .system)
                .frame(width: size.width, height: size.height))
        renderer.scale = 2
        return try XCTUnwrap(renderer.uiImage)
    }

    private func image(of window: UIWindow) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { context in
            window.layer.render(in: context.cgContext)
        }
    }

    private func sampleCenter(of image: UIImage) -> UInt32 {
        guard let cg = image.cgImage else { return 0 }
        let x = cg.width / 2
        let y = cg.height / 2
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let address = buffer.baseAddress,
                  let context = CGContext(
                    data: address, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.translateBy(x: CGFloat(-x), y: CGFloat(-y))
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        guard drawn else { return 0 }
        return (UInt32(pixel[0]) << 16) | (UInt32(pixel[1]) << 8) | UInt32(pixel[2])
    }

    private func distinctColorCount(in image: UIImage) -> Int {
        guard let pixels = rgbaBytes(image) else { return 0 }
        var colors = Set<UInt32>()
        for index in stride(from: 0, to: pixels.count, by: 4) {
            colors.insert((UInt32(pixels[index]) << 16) | (UInt32(pixels[index + 1]) << 8)
                | UInt32(pixels[index + 2]))
        }
        return colors.count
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
            context.interpolationQuality = .none
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? pixels : nil
    }

    private func attach(_ window: UIWindow, name: String) {
        let attachment = XCTAttachment(image: image(of: window))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Reports both the real UIKit contrast signal and the app choice through the
/// accessibility tree, so the trait injection is asserted where SwiftUI sees
/// it rather than only on the rendered palette.
private struct ContrastProbe: View {
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.wiltedContrast) private var appContrast

    var body: some View {
        Rectangle()
            .fill(WiltedTheme.color(.page))
            .accessibilityElement(children: .ignore)
            .accessibilityValue(
                "\(systemContrast == .increased ? "increased" : "standard")-\(appContrast.rawValue)")
            .accessibilityIdentifier("contrast-probe")
    }
}

@MainActor
private final class PhoneContrastHarness: ObservableObject {
    @Published var contrast: WiltedTheme.Contrast = .system
}

private struct FixedPhoneSwatch: View {
    let scheme: ColorScheme

    var body: some View {
        Rectangle().fill(WiltedTheme.color(.page, scheme: scheme))
    }
}

private struct PhoneLiveContrastHost: View {
    @ObservedObject var harness: PhoneContrastHarness
    let scheme: ColorScheme

    var body: some View {
        FixedPhoneSwatch(scheme: scheme)
            .environment(\.wiltedContrast, .system)
            .background {
                LibraryContrastTraitOverride(preference: harness.contrast)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

/// The production sheet is presented under the root's environment; the test
/// hosts it directly, so this wrapper supplies the same live value.
private struct LiveSettingsHost: View {
    @ObservedObject var settings: LibrarySettingsStore
    let model: LibraryAppModel

    var body: some View {
        LibrarySettingsView(settings: settings, model: model, playingID: nil, onDone: {})
            .environment(\.wiltedContrast, settings.contrast)
            .background {
                LibraryContrastTraitOverride(preference: settings.contrast)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct PhonePaletteReference: View {
    let scheme: ColorScheme
    let usesTheme: Bool

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(color(.page)).frame(height: 70)
            Rectangle().fill(color(.card)).frame(height: 70)
                .overlay(Rectangle().stroke(color(.steel), lineWidth: 2))
            Rectangle().fill(color(.secondaryText)).frame(height: 20)
        }
        .environment(\.colorScheme, scheme)
    }

    private func color(_ token: WiltedTheme.ColorToken) -> Color {
        usesTheme
            ? WiltedTheme.color(token, scheme: scheme)
            : Color(hex: WiltedTheme.hex(for: token, scheme: scheme))
    }
}
