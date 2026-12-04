import AppKit
import Combine
import SwiftUI
import XCTest
@testable import WiltedMac

/// The Mac's optional stronger palette: the frozen default values, the two
/// signals that select the increased palette, live environment invalidation,
/// and the real settings, transcript and player surfaces that consume it.
@MainActor
final class WiltedHigherContrastTests: XCTestCase {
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
        XCTAssertEqual(WiltedTheme.lightHex[.wiltedLeaf], 0x4D6B22)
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
            XCTAssertGreaterThanOrEqual(
                WiltedTheme.contrastRatio(steel, page), 3.0,
                "\(label) card boundary on page must clear 3:1")
            XCTAssertGreaterThanOrEqual(
                WiltedTheme.contrastRatio(steel, card), 3.0,
                "\(label) card boundary on card must clear 3:1")
            for token in [WiltedTheme.ColorToken.wiltedLeaf, .progress, .success, .stale, .degraded, .error] {
                XCTAssertGreaterThanOrEqual(
                    WiltedTheme.contrastRatio(
                        WiltedTheme.hex(for: token, scheme: scheme, contrast: .higher), page), 4.5,
                    "\(label) \(token) must remain legible for status text")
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

    func testEveryTokenGainsContrastInBothSchemes() {
        for scheme in [ColorScheme.light, .dark] {
            let page = WiltedTheme.hex(for: .page, scheme: scheme, contrast: .higher)
            let normalPage = WiltedTheme.hex(for: .page, scheme: scheme)
            let normalSecondary = WiltedTheme.hex(for: .secondaryText, scheme: scheme)
            let higherSecondary = WiltedTheme.hex(for: .secondaryText, scheme: scheme, contrast: .higher)
            XCTAssertGreaterThan(
                WiltedTheme.contrastRatio(higherSecondary, page),
                WiltedTheme.contrastRatio(normalSecondary, normalPage),
                "Higher must be a visible improvement, not an equal palette")
            for token in WiltedTheme.ColorToken.allCases {
                let normal = WiltedTheme.hex(for: token, scheme: scheme)
                let higher = WiltedTheme.hex(for: token, scheme: scheme, contrast: .higher)
                XCTAssertNotEqual(normal, higher, "\(token) must actually change in Higher")
            }
        }
    }

    func testSystemAndAppSignalsSelectTheSamePalette() {
        XCTAssertTrue(WiltedTheme.allowsIncreasedContrast, "the Mac follows the reviewed palette")
        for preference in WiltedTheme.Contrast.allCases {
            for system in [ColorSchemeContrast.standard, .increased] {
                let selected = WiltedTheme.effectiveContrast(preference: preference, system: system)
                if preference == .higher || system == .increased {
                    XCTAssertEqual(selected, .higher)
                } else {
                    XCTAssertEqual(selected, .system)
                }
            }
        }
        XCTAssertEqual(
            WiltedTheme.effectiveContrast(
                preference: .higher, system: .higher, allowsIncreasedContrast: false),
            .system, "the Watch remote stays on the original tokens this release")
    }

    func testDynamicColorsResolveAgainstTheEnvironment() {
        var environment = EnvironmentValues()
        environment.colorScheme = .dark
        XCTAssertEqual(
            WiltedTheme.color(.page, scheme: .dark).resolve(in: environment),
            WiltedTheme.resolvedColor(.page, scheme: .dark, contrast: .system, in: environment))
        XCTAssertEqual(
            WiltedTheme.color(.page).resolve(in: environment),
            WiltedTheme.resolvedColor(.page, scheme: .dark, contrast: .system, in: environment))

        environment.wiltedSystemContrast = .higher
        XCTAssertEqual(
            WiltedTheme.color(.page, scheme: .dark).resolve(in: environment),
            WiltedTheme.resolvedColor(.page, scheme: .dark, contrast: .higher, in: environment),
            "the platform Increase Contrast signal must select the stronger palette")

        environment.colorScheme = .light
        environment.wiltedSystemContrast = .system
        environment.wiltedContrast = .higher
        XCTAssertEqual(
            WiltedTheme.color(.page, scheme: .light).resolve(in: environment),
            WiltedTheme.resolvedColor(.page, scheme: .light, contrast: .higher, in: environment),
            "the app override must select the stronger palette without the platform setting")

        environment.wiltedContrast = .system
        environment.wiltedSystemContrast = .higher
        XCTAssertEqual(
            WiltedTheme.color(.secondaryText).resolve(in: environment),
            WiltedTheme.resolvedColor(.secondaryText, scheme: .light, contrast: .higher, in: environment))
    }

    // MARK: - Live switching

    func testAViewRepaintsWhenOnlyTheContrastEnvironmentChanges() {
        let harness = WiltedContrastHarness()
        let swatch = LiveContrastHost(harness: harness, scheme: .light)
            .environment(\.colorScheme, .light)
            .environment(\.wiltedSystemContrast, .system)
            .frame(width: 80, height: 60)
        let hosting = NSHostingView(rootView: swatch)
        hosting.frame = NSRect(x: 0, y: 0, width: 80, height: 60)
        let window = WiltedMacHeadless.offscreenWindow(hosting: hosting)
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let before = sampleCenter(of: hosting)
        harness.contrast = .higher
        // Poll the sampled pixel until the repaint lands, rather than spinning for a fixed time.
        let deadline = Date().addingTimeInterval(5)
        var after = before
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            hosting.needsDisplay = true
            hosting.displayIfNeeded()
            after = sampleCenter(of: hosting)
        } while after == before && Date() < deadline

        XCTAssertEqual(before, WiltedTheme.hex(for: .page, scheme: .light))
        XCTAssertEqual(after, WiltedTheme.hex(for: .page, scheme: .light, contrast: .higher),
                       "a fixed Color token must re-resolve when only the override changes")
    }

    func testTheInjectedPlatformSignalRepaintsAHeadlessSurface() throws {
        let size = CGSize(width: 80, height: 60)
        let normal = try WiltedMacHeadless.render(
            FixedContrastSwatch(scheme: .light), size: size)
        let increased = try WiltedMacHeadless.render(
            FixedContrastSwatch(scheme: .light)
                .environment(\.wiltedSystemContrast, .higher),
            size: size)
        XCTAssertEqual(centerHex(of: normal), WiltedTheme.hex(for: .page, scheme: .light))
        XCTAssertEqual(
            centerHex(of: increased),
            WiltedTheme.hex(for: .page, scheme: .light, contrast: .higher),
            "the resolved platform signal must reach a real offscreen render")
    }

    // MARK: - The default path is unchanged

    func testTheDefaultPalettePaintsExactlyAsTheFixedColorsDid() throws {
        for scheme in [ColorScheme.light, .dark] {
            let themed = PaletteReference(scheme: scheme, usesTheme: true)
            let fixed = PaletteReference(scheme: scheme, usesTheme: false)
            let size = CGSize(width: 320, height: 180)
            let themedBitmap = try WiltedMacHeadless.render(themed, size: size)
            let fixedBitmap = try WiltedMacHeadless.render(fixed, size: size)
            XCTAssertLessThan(
                differingPixelFraction(themedBitmap, fixedBitmap), 0.0001,
                "an untouched setting must draw the exact colors this app shipped")
        }
    }

    func testThePlayerAndEveryDefaultSurfaceAreUnchangedUntilHigherIsOn() throws {
        let model = makeModel("contrast-player")
        let episode = WiltedMacEpisode(
            id: "contrast-quiet-machines", title: "Quiet Machines", feedTitle: "Field Notes",
            summary: "A walk through the machines that keep the field office quiet.",
            notes: WiltedMacModel.fixtureEpisodeNotes, artworkURL: nil,
            releasedAt: Date(timeIntervalSince1970: 1_699_827_200), durationSeconds: 1482,
            playbackSeconds: 90, downloadState: .completed, preparationState: .prepared(summary: "Ready"))
        model.installPlaybackStateForTesting(episode: episode, isPlaying: true, position: 90, duration: 1482)
        let passages = ["Quiet machines are easy to miss.", "The quiet pump moves water."]
        model.currentTranscript = WiltedMacTranscript(
            availability: .available, text: passages.joined(separator: "\n"),
            cues: passages.enumerated().map { index, text in
                WiltedMacTranscriptCue(
                    id: index, startSeconds: Double(index * 75),
                    endSeconds: Double((index + 1) * 75), text: text, speaker: "Host")
            }, timingSource: "Synthetic fixture")
        let pane = WiltedMacNowPlayingPane(model: model, state: .constant(WiltedMacPaneState()))
        let size = CGSize(width: 640, height: 740)
        let implicit = try WiltedMacHeadless.render(pane, size: size)
        let standard = try WiltedMacHeadless.render(
            pane.environment(\.wiltedContrast, .system), size: size)
        XCTAssertLessThan(
            differingPixelFraction(implicit, standard), 0.0001,
            "an absent setting must draw the player exactly as System does")
        let higher = try WiltedMacHeadless.render(
            pane.environment(\.wiltedContrast, .higher), size: size)
        XCTAssertGreaterThan(
            differingPixelFraction(implicit, higher), 0.02,
            "the player must consume the stronger palette")
        attach(higher, name: "mac-higher-contrast-player-light")
    }

    // MARK: - Settings

    func testTheAppearanceCardOffersBothChoicesAndRepaintsAt800() throws {
        let model = makeModel("contrast-settings", arguments: ["--wilted-ui-fixture-ready"])
        model.setContrast(.system)
        let standard = try WiltedMacHeadless.render(
            WiltedMacSettingsView(model: model).appearanceCard
                .environment(\.wiltedContrast, model.contrast)
                .environment(\.wiltedTextScale, model.textScale),
            size: CGSize(width: 800, height: 520))
        let text = try WiltedMacHeadless.recognizedText(
            WiltedMacSettingsView(model: model).appearanceCard
                .environment(\.wiltedContrast, model.contrast)
                .environment(\.wiltedTextScale, model.textScale),
            size: CGSize(width: 800, height: 520)).joined(separator: " ")
        XCTAssertTrue(text.localizedCaseInsensitiveContains("Contrast"), text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("Higher"), text)

        model.setContrast(.higher)
        XCTAssertEqual(WiltedMacModel.loadContrast(from: model.preferences), .higher)
        let higher = try WiltedMacHeadless.render(
            WiltedMacSettingsView(model: model).appearanceCard
                .environment(\.wiltedContrast, model.contrast)
                .environment(\.wiltedTextScale, model.textScale),
            size: CGSize(width: 800, height: 520))
        XCTAssertGreaterThan(
            differingPixelFraction(standard, higher), 0.05,
            "the appearance card must repaint when Higher is selected")
        attach(higher, name: "mac-higher-contrast-settings-800")
        XCTAssertEqual(WiltedMacModel.loadContrast(from: model.preferences), .higher)
    }

    func testThePreferenceDefaultsToSystemAndSurvivesRelaunch() async {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let first = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("contrast-prefs"),
            preferences: preferences)
        XCTAssertEqual(first.contrast, .system, "the Mac default changes nothing")
        first.setContrast(.higher)

        let relaunched = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("contrast-relaunch"),
            preferences: preferences)
        XCTAssertEqual(relaunched.contrast, .higher)

        preferences.set("a-palette-from-a-later-build", forKey: WiltedMacModel.contrastPreferenceKey)
        XCTAssertEqual(WiltedMacModel.loadContrast(from: preferences), .system,
                       "an unreadable choice follows the platform")
        await first.close()
        await relaunched.close()
    }

    // MARK: - Real reading layouts

    func testSelectedAndSearchedTranscriptCuesAt800AndTheLargestMinimumWidth864() throws {
        let cues = [
            WiltedTranscriptCueLine(id: 0, startSeconds: 0, text: "First line before the search."),
            WiltedTranscriptCueLine(
                id: 1, startSeconds: 12,
                text: "A selected cue keeps its reading font while the word transcript is highlighted for search."),
            WiltedTranscriptCueLine(
                id: 2, startSeconds: 30,
                text: "A third line after the selected cue, long enough to wrap at the compact rail width.")
        ]
        for (width, scale, name) in [
            (CGFloat(800), WiltedTheme.TextScale.standard, "mac-higher-contrast-transcript-800-standard"),
            (CGFloat(864), .largest, "mac-higher-contrast-transcript-864-largest")
        ] {
            let content = WiltedSyncedTranscriptView(
                cues: cues, activeCueID: 1, selectedCueID: 1, highlightQuery: "transcript",
                identifier: "higher-contrast-transcript") { _ in }
                .environment(\.wiltedContrast, .higher)
                .environment(\.wiltedTextScale, scale)
            let height = scale == .largest ? CGFloat(900) : CGFloat(620)
            let bitmap = try WiltedMacHeadless.render(content, size: CGSize(width: width, height: height))
            XCTAssertGreaterThan(
                WiltedMacHeadless.distinctColorCount(in: bitmap), 8,
                "\(name) must paint the selection, the highlight and the surrounding chrome")
        }

        // Both states stay distinguishable under the stronger palette.
        for scheme in [ColorScheme.light, .dark] {
            let page = WiltedTheme.hex(for: .page, scheme: scheme, contrast: .higher)
            let leaf = WiltedTheme.hex(for: .wiltedLeaf, scheme: scheme, contrast: .higher)
            let selected = blend(leaf, over: page, alpha: 0.18)
            let searched = blend(leaf, over: page, alpha: 0.28)
            XCTAssertGreaterThanOrEqual(
                WiltedTheme.contrastRatio(
                    WiltedTheme.hex(for: .primaryText, scheme: scheme, contrast: .higher), selected), 7.0)
            XCTAssertGreaterThanOrEqual(
                WiltedTheme.contrastRatio(
                    WiltedTheme.hex(for: .secondaryText, scheme: scheme, contrast: .higher), searched), 7.0)
            XCTAssertNotEqual(selected, searched, "selection and search must not collapse into one wash")
        }
    }

    func testTheMacRootPublishesTheChoiceToEveryWindowAndSheet() throws {
        let root = WiltedMacHeadless.sourceRoot()
        let rootView = try String(
            contentsOf: root.appendingPathComponent("WiltedMac/Views/WiltedMacRootView.swift"),
            encoding: .utf8)
        XCTAssertTrue(rootView.contains(".environment(\\.wiltedContrast, model.contrast)"),
                      "the Mac root must publish the choice to every state, sheet and player")
        let settings = try String(
            contentsOf: root.appendingPathComponent("WiltedMac/Views/WiltedMacSettingsView.swift"),
            encoding: .utf8)
        XCTAssertTrue(settings.contains("\"wilted-contrast\""))
        XCTAssertTrue(settings.contains("\"wilted-appearance-help\""))
        XCTAssertTrue(settings.contains("System contrast follows your Mac's Increase Contrast setting"))
        XCTAssertTrue(settings.contains("model.setContrast"))
    }

    func testNativeFocusAndLinkBehaviorAreUntouched() throws {
        let root = WiltedMacHeadless.sourceRoot()
        for path in [
            "Shared/WiltedTheme.swift", "WiltedMac/Views/WiltedMacRootView.swift",
            "WiltedMac/Views/WiltedMacSettingsView.swift", "WiltedMac/Views/WiltedMacTranscriptPanels.swift"
        ] {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(source.contains("focusEffectDisabled"), "\(path) must keep native focus")
        }
        let link = try WiltedMacHeadless.viewSource("WiltedMacTextLinkStyle.swift")
        XCTAssertTrue(link.contains("pointerStyle(.link)"))
    }

    func testTheWatchKeepsTheOriginalTokens() throws {
        let root = WiltedMacHeadless.sourceRoot()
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

    private func makeModel(_ suffix: String, arguments: [String] = []) -> WiltedMacModel {
        WiltedMacModel(
            arguments: arguments, stateDirectoryOverride: wiltedTemporaryDirectory(suffix),
            preferences: WiltedMacTestPreferences.ephemeral())
    }

    private func sampleCenter(of view: NSView) -> UInt32 {
        guard let bitmap = snapshot(of: view), let color = bitmap.colorAt(
            x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2) else { return 0 }
        return hex(of: color)
    }

    private func centerHex(of bitmap: NSBitmapImageRep) -> UInt32 {
        guard let color = bitmap.colorAt(
            x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2) else { return 0 }
        return hex(of: color)
    }

    private func snapshot(of view: NSView) -> NSBitmapImageRep? {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bitmapFormat: [], bytesPerRow: 0, bitsPerPixel: 0)
        guard let bitmap else { return nil }
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func hex(of color: NSColor) -> UInt32 {
        guard let converted = color.usingColorSpace(.sRGB) else { return 0 }
        let red = UInt32((converted.redComponent * 255).rounded())
        let green = UInt32((converted.greenComponent * 255).rounded())
        let blue = UInt32((converted.blueComponent * 255).rounded())
        return (red << 16) | (green << 8) | blue
    }

    private func hexDistance(_ first: UInt32, _ second: UInt32) -> Int {
        [16, 8, 0].reduce(0) { distance, shift in
            max(distance, abs(Int((first >> UInt32(shift)) & 0xFF)
                - Int((second >> UInt32(shift)) & 0xFF)))
        }
    }

    private func blend(_ foreground: UInt32, over background: UInt32, alpha: Double) -> UInt32 {
        [16, 8, 0].reduce(UInt32(0)) { sum, shift in
            let front = Double((foreground >> UInt32(shift)) & 0xFF)
            let back = Double((background >> UInt32(shift)) & 0xFF)
            let mixed = UInt32((front * alpha + back * (1 - alpha)).rounded())
            return sum | (mixed << UInt32(shift))
        }
    }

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
                .font(.system(size: 96, weight: .black))
                .foregroundStyle(WiltedTheme.color(text, scheme: scheme))
        }
        .environment(\.wiltedContrast, .higher)
        let bitmap = try WiltedMacHeadless.render(view, size: CGSize(width: 240, height: 140))
        var strongest = RenderedContrast(hex: background, ratio: 1)
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                let pixel = hex(of: color)
                let ratio = WiltedTheme.contrastRatio(pixel, background)
                if ratio > strongest.ratio { strongest = RenderedContrast(hex: pixel, ratio: ratio) }
            }
        }
        return strongest
    }

    private func renderedSwatchContrast(
        _ token: WiltedTheme.ColorToken, on surface: WiltedTheme.ColorToken, scheme: ColorScheme
    ) throws -> RenderedContrast {
        let view = ZStack {
            Rectangle().fill(WiltedTheme.color(surface, scheme: scheme))
            Rectangle().fill(WiltedTheme.color(token, scheme: scheme))
                .frame(width: 80, height: 80)
        }
        .environment(\.wiltedContrast, .higher)
        let bitmap = try WiltedMacHeadless.render(view, size: CGSize(width: 240, height: 140))
        guard let center = bitmap.colorAt(x: 120, y: 70),
              let corner = bitmap.colorAt(x: 4, y: 4) else {
            return RenderedContrast(hex: 0, ratio: 0)
        }
        return RenderedContrast(
            hex: hex(of: center),
            ratio: WiltedTheme.contrastRatio(hex(of: center), hex(of: corner)))
    }

    private func differingPixelFraction(_ first: NSBitmapImageRep, _ second: NSBitmapImageRep) -> Double {
        guard let a = first.cgImage, let b = second.cgImage,
              a.width == b.width, a.height == b.height else { return 1 }
        guard let firstPixels = rgbaBytes(first), let secondPixels = rgbaBytes(second),
              firstPixels.count == secondPixels.count, !firstPixels.isEmpty else { return 1 }
        var different = 0
        for index in stride(from: 0, to: firstPixels.count, by: 4) where
            abs(Int(firstPixels[index]) - Int(secondPixels[index])) > 3
            || abs(Int(firstPixels[index + 1]) - Int(secondPixels[index + 1])) > 3
            || abs(Int(firstPixels[index + 2]) - Int(secondPixels[index + 2])) > 3
            || abs(Int(firstPixels[index + 3]) - Int(secondPixels[index + 3])) > 3 {
            different += 1
        }
        return Double(different) / Double(firstPixels.count / 4)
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

/// A palette swatch rendered from the theme or from the frozen hex values it
/// must match. Internal so the fixed `Color(hex:)` comparison is not erased by
/// the compiler.
private struct PaletteReference: View {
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

@MainActor
private final class WiltedContrastHarness: ObservableObject {
    @Published var contrast: WiltedTheme.Contrast = .system
}

/// No body input changes, so this swatch only repaints if the `ShapeStyle`
/// itself is re-resolved against the new environment.
private struct FixedContrastSwatch: View {
    let scheme: ColorScheme

    var body: some View {
        Rectangle().fill(WiltedTheme.color(.page, scheme: scheme))
    }
}

private struct LiveContrastHost: View {
    @ObservedObject var harness: WiltedContrastHarness
    let scheme: ColorScheme

    var body: some View {
        FixedContrastSwatch(scheme: scheme)
            .environment(\.wiltedContrast, harness.contrast)
    }
}
