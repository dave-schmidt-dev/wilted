import AppKit
import SwiftUI
import Vision
import XCTest
@testable import WiltedMac

/// Shared pieces of the headless journeys that replaced the Mac XCUITest launches: a model built from
/// the same `--wilted-ui-fixture-*` arguments, a polling wait, offscreen rendering, and view source.
@MainActor
enum WiltedMacHeadless {
    static let windowCanvas = CGSize(width: 1100, height: 700)

    /// A model on a fresh state directory, started the way the fixture launch starts it. A podcast
    /// fixture saves its rows in the background, so this waits for that before a test acts on them.
    static func model(
        _ test: XCTestCase, _ arguments: [String], suffix: String = "headless-journey"
    ) async -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: arguments, stateDirectoryOverride: test.wiltedTemporaryDirectory(suffix),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        await model.waitForFixturePodcastInstallForTesting()
        return model
    }

    /// AXLabel read without trusting its declared `String` type; see `accessibilityText`.
    static func accessibilityLabel(of node: Any) -> String? {
        accessibilityText(of: node, NSSelectorFromString("accessibilityLabel"))
    }

    /// AXTitle read without trusting its declared `String` type; see `accessibilityText`.
    static func accessibilityTitle(of node: Any) -> String? {
        accessibilityText(of: node, NSSelectorFromString("accessibilityTitle"))
    }

    /// SwiftUI can vend an `NSAttributedString` for a text attribute AppKit declares as a string.
    /// Bridged as a Swift `String`, its first use raises an Objective-C exception, and inside an
    /// async test that exception aborts the test host. Reading the raw object avoids the bridge.
    static func accessibilityText(of node: Any, _ selector: Selector) -> String? {
        guard let object = node as? NSObject, object.responds(to: selector),
              let raw = object.perform(selector)?.takeUnretainedValue() else { return nil }
        if let attributed = raw as? NSAttributedString { return attributed.string }
        return raw as? String
    }

    /// Polls `condition` until it holds; fails the test with `what` after `timeout`.
    @discardableResult
    static func eventually(
        _ what: String, timeout: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        if condition() { return true }
        XCTFail("Timed out waiting for \(what)", file: file, line: line)
        return false
    }

    /// Settles every in-flight Keep / Skip / Restore writer.
    static func drainDecisions(_ model: WiltedMacModel) async {
        for writer in Array(model.subscriptionWriteTasks.values) { await writer.value }
    }

    /// The Mac app's source root, from this file's location.
    static func sourceRoot(_ file: String = #filePath) -> URL {
        URL(fileURLWithPath: file).deletingLastPathComponent().deletingLastPathComponent()
    }

    static func viewSource(_ name: String, file: String = #filePath) throws -> String {
        try String(
            contentsOf: sourceRoot(file).appendingPathComponent("WiltedMac/Views/\(name)"), encoding: .utf8)
    }

    static func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// A scroll reader needs a window-backed layout pass before its target can be captured.
    static func offscreenWindow(hosting view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        return window
    }

    /// Mounts a view in a real offscreen window so SwiftUI scroll readers and
    /// appearance handlers run as they do in the app window.
    static func hosted<Root: View>(
        _ root: Root, size: CGSize = windowCanvas
    ) -> (view: NSHostingView<AnyView>, window: NSWindow) {
        let content = AnyView(root.environment(\.colorScheme, .light)
            .frame(width: size.width, height: size.height))
        let view = NSHostingView(rootView: content)
        view.frame = NSRect(origin: .zero, size: size)
        let window = offscreenWindow(hosting: view)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return (view, window)
    }

    /// Returns the largest hosted scroll view, which is the destination body
    /// when a page contains smaller nested lists or the sidebar.
    static func destinationScrollView(in root: NSView) -> NSScrollView? {
        func descendants(of view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants(of: $0) }
        }
        return descendants(of: root).compactMap { $0 as? NSScrollView }.max {
            ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
        }
    }

    /// Captures and recognizes the visible pixels of a mounted view.
    static func recognizedText<Root: View>(in hostedView: NSHostingView<Root>) throws -> [String] {
        try recognizedLines(in: snapshot(of: hostedView)).map(\.text)
    }

    /// Captures the currently visible pixels of a mounted view.
    static func snapshot<Root: View>(of hostedView: NSHostingView<Root>) throws -> NSBitmapImageRep {
        hostedView.window?.displayIfNeeded()
        hostedView.layoutSubtreeIfNeeded()
        let size = hostedView.bounds.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bitmapFormat: [], bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        hostedView.cacheDisplay(in: hostedView.bounds, to: bitmap)
        return bitmap
    }

    /// Renders `view` offscreen in light mode and returns its bitmap.
    static func render<V: View>(_ view: V, size: CGSize = windowCanvas, scale: Int = 1) throws -> NSBitmapImageRep {
        let hostingView = NSHostingView(
            rootView: view.environment(\.colorScheme, .light).frame(width: size.width, height: size.height))
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bitmapFormat: [], bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        return bitmap
    }

    /// Count of distinct 8-bit RGB colours in `region` of `bitmap`, read from the raw pixel bytes in one
    /// pass instead of converting every pixel through `colorAt`. Bitmaps whose layout is not 8-bit
    /// chunky RGB(A) take the per-pixel device-RGB path. The raw count is never lower than the old
    /// converted one, which could merge neighbouring 8-bit values when rounding the conversion.
    static func distinctColorCount(in bitmap: NSBitmapImageRep, region: NSRect? = nil) -> Int {
        let bounds = region ?? NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        let width = bitmap.pixelsWide
        let rows = max(0, Int(bounds.minY))..<max(0, min(Int(bounds.maxY), bitmap.pixelsHigh))
        let columns = max(0, Int(bounds.minX))..<max(0, min(Int(bounds.maxX), width))
        var colors = Set<UInt32>()
        guard let pixels = rawRGBA8(of: bitmap) else {
            for y in rows {
                for x in columns {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    colors.insert(deviceKey(color))
                }
            }
            return colors.count
        }
        for y in rows {
            for x in columns {
                let i = (y * width + x) * 4
                colors.insert(UInt32(pixels[i]) << 16 | UInt32(pixels[i + 1]) << 8 | UInt32(pixels[i + 2]))
            }
        }
        return colors.count
    }

    private static func deviceKey(_ color: NSColor) -> UInt32 {
        UInt32((color.redComponent * 255).rounded()) << 16 | UInt32((color.greenComponent * 255).rounded()) << 8
            | UInt32((color.blueComponent * 255).rounded())
    }

    /// Un-premultiplied RGBA bytes read straight from an 8-bit chunky RGB(A) bitmap in its own colour
    /// space, with no conversion; nil for any other layout.
    static func rawRGBA8(of bitmap: NSBitmapImageRep) -> [UInt8]? {
        let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
        let bytes = bitmap.bitsPerPixel / 8
        guard width > 0, height > 0, bitmap.bitsPerSample == 8, !bitmap.isPlanar,
              bitmap.samplesPerPixel == bytes, bytes == 3 || bytes == 4, bitmap.hasAlpha == (bytes == 4),
              bitmap.bitmapFormat.isDisjoint(with: [.alphaFirst, .floatingPointSamples, .sixteenBitBigEndian,
                                                    .sixteenBitLittleEndian, .thirtyTwoBitBigEndian,
                                                    .thirtyTwoBitLittleEndian]),
              bitmap.colorSpace.colorSpaceModel == .rgb, let data = bitmap.bitmapData else { return nil }
        var out = [UInt8](repeating: 255, count: width * height * 4)
        let straight = bitmap.bitmapFormat.contains(.alphaNonpremultiplied)
        for y in 0..<height {
            let row = data + y * bitmap.bytesPerRow
            for x in 0..<width {
                let alpha = bytes == 4 ? Int(row[x * bytes + 3]) : 255, o = (y * width + x) * 4
                for c in 0..<3 {
                    let v = Int(row[x * bytes + c])
                    out[o + c] = UInt8(straight || alpha == 255 || alpha == 0 ? v : min(255, (v * 255 + alpha / 2) / alpha))
                }
                out[o + 3] = UInt8(alpha)
            }
        }
        return out
    }

    /// The bitmap redrawn once into 8-bit RGBA in `colorSpace`.
    static func rgba8Pixels(of bitmap: NSBitmapImageRep, colorSpace: CGColorSpace) -> [UInt8]? {
        let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
        guard width > 0, height > 0, let image = bitmap.cgImage else { return nil }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = out.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? out : nil
    }

    /// The text a hosted view draws, read back from its rendered pixels with Vision, one string per
    /// recognized line. SwiftUI vends no accessibility tree to a view that no assistive technology is
    /// attached to, so a headless test cannot read identifiers; what it can read is what a person sees.
    static func recognizedText<V: View>(_ view: V, size: CGSize = windowCanvas) throws -> [String] {
        try recognizedLines(view, size: size).map(\.text)
    }

    static func showSectionText(
        _ page: WiltedMacShowSettingsView, _ section: WiltedMacShowSettingsView.Section,
        width: CGFloat = 800
    ) throws -> [String] {
        let height: CGFloat = switch section {
        case .newEpisodes, .ads: 650
        case .playback: 360
        case .type: 240
        case .details: 900
        }
        return try recognizedLines(page.sectionContent(section), size: CGSize(width: width, height: height),
                                   readEnglish: true, readColumns: section == .ads).map(\.text)
    }

    /// The same lines with their vertical position, top of the view first.
    static func recognizedLines<V: View>(
        _ view: V, size: CGSize = windowCanvas, readEnglish: Bool = false,
        readColumns: Bool = false
    ) throws -> [(text: String, top: CGFloat)] {
        let scale = 2
        // Vision misses text that touches the image edge, so the view sits inside a margin.
        let content = view.padding(24)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.white)
        let bitmap = try render(content, size: size, scale: scale)
        return try recognizedLines(in: bitmap, readEnglish: readEnglish, readColumns: readColumns)
    }

    static func recognizedLines(
        in bitmap: NSBitmapImageRep, readEnglish: Bool = false, readColumns: Bool = false
    ) throws -> [(text: String, top: CGFloat)] {
        let cgImage = try XCTUnwrap(bitmap.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        if readEnglish {
            request.recognitionLanguages = ["en-US"]
            request.customWords = ["Wilted", "Larder", "labelling"]
        }
        request.usesLanguageCorrection = readEnglish
        // The default skips text shorter than 1/32 of the image, which drops body copy in a tall render.
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        // Ads has labels on the left and multiline explanations on the right.
        // Keep a paragraph contiguous even when its label shares a baseline.
        let lines = (request.results ?? []).sorted { lhs, rhs in
            if readColumns {
                let left = lhs.boundingBox.minX < 0.16
                let right = rhs.boundingBox.minX < 0.16
                if left != right { return left }
            }
            return lhs.boundingBox.maxY > rhs.boundingBox.maxY
        }
        return lines.compactMap { observation in
            observation.topCandidates(1).first.map { ($0.string, 1 - observation.boundingBox.maxY) }
        }
    }
}

/// An early-exit replacement for a fixed spin of `Task.yield` plus 5 ms sleeps. It waits for the
/// model's playback quiescence, then polls a fingerprint of the state the caller asserts on and returns
/// once that state has stopped changing for `quietPolls` polls. A caller whose work never goes quiet
/// (a held gate, a ticking backend) runs to `cap` polls, exactly as the old fixed spin did.
@MainActor
enum WiltedMacSettling {
    private final class Flag { var done = false }

    /// The model state the playback, queue, undo, library-read and preparation assertions read.
    static func fingerprint(of model: WiltedMacModel) -> String {
        [
            String(describing: model.episodes), String(describing: model.articles),
            String(describing: model.podcastQueueIDs), String(describing: model.currentPodcastEpisodeID),
            String(describing: model.undoableSkip?.id), String(describing: model.undoableRemoval),
            String(describing: model.undoToast.offers.count), String(describing: model.subscriptions),
            String(describing: model.feedRefreshStates), String(describing: model.pendingFeedWrites),
            String(describing: model.preparation), String(describing: model.playbackError),
            String(describing: model.podcastOperationMessage), String(describing: model.playbackOperationStatus),
            "\(model.libraryReadEpoch)/\(model.lastAppliedLibraryReadEpoch)/\(model.preparationRequestSequence)"
        ].joined(separator: "|")
    }

    static func settle(
        _ model: WiltedMacModel, cap: Int, quietPolls: Int = 8,
        extra: () async -> String = { "" }
    ) async throws {
        let flag = Flag()
        let waiter = Task { @MainActor in
            await model.waitForPlaybackOperationForTesting()
            flag.done = true
        }
        defer { _ = waiter }
        var last = ""
        var quiet = 0
        for _ in 0..<cap {
            await Task.yield()
            try await Task.sleep(nanoseconds: 5_000_000)
            let now = "\(flag.done)|" + fingerprint(of: model) + "|" + (await extra())
            if flag.done, now == last {
                quiet += 1
                if quiet >= quietPolls { return }
            } else {
                quiet = 0
                last = now
            }
        }
    }
}
