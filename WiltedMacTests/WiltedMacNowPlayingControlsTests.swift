import AppKit
import SwiftUI
import Vision
import XCTest
import WiltedLibrary
@testable import WiltedMac

extension WiltedMacHeadless {
    /// These synthetic players have no store to bootstrap. Mount the same root
    /// and reader that handle normal navigation once the store is ready.
    static func playerTask(_ model: WiltedMacModel, _ section: WiltedMacPlayerSection?) -> WiltedMacRootView {
        model.startupState = .ready
        return WiltedMacRootView(model: model, initialPlayerPresentation: section)
    }

    static func playerActions(_ model: WiltedMacModel) -> some View {
        WiltedMacPlaybackActions(model: model, showingMore: .constant(true)) {}
    }
}

@MainActor
final class WiltedMacNowPlayingControlsTests: XCTestCase {
    private let widths: [CGFloat] = [WiltedMacShellLayout.windowMinimumWidth(), 1280]
    private let height: CGFloat = 740

    func testSpeedStaysAboveTheReaderAndMoreStaysClosedAtNarrowAndWideWidths() async throws {
        let model = paneModel()
        var pageBrightness: [String: CGFloat] = [:]
        for fault in [false, true] {
            setFault(fault, on: model)
            for width in widths {
                for scheme in [ColorScheme.light, .dark] {
                    let name = "now-playing-controls-\(Int(width))-\(fault ? "fault" : "rest")-\(scheme == .dark ? "dark" : "light")"
                    let pane = WiltedMacHeadless.playerTask(model, .transcript)
                        .environment(\.colorScheme, scheme)
                    let size = CGSize(width: width, height: height)
                    let bitmap = try WiltedMacHeadless.render(pane, size: size)
                    XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: bitmap), 8, name)
                    let corner = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
                    pageBrightness[name] = (corner.redComponent + corner.greenComponent + corner.blueComponent) / 3
                    try keep(bitmap, name: name)
                    guard scheme == .light else { continue }
                    let lines = try recognizedFrames(pane, size: size)
                    let context = "\(name): \(lines.map(\.text))"
                    func line(_ label: String) throws -> CGRect {
                        try XCTUnwrap(lines.first {
                            $0.text.replacingOccurrences(of: " ", with: "").contains(label)
                        }, context).frame
                    }
                    let back = try line("Returnto")
                    let completion = try line("Markcompleted")
                    let more = try line("More")
                    for frame in [try line("QuietMachines"), completion, more, try line("Transcript"), try line("1.25")] {
                        XCTAssertGreaterThanOrEqual(frame.minX, 0, context)
                        XCTAssertLessThanOrEqual(frame.maxX, width, context)
                        XCTAssertLessThan(frame.maxY, back.minY, context)
                    }
                    XCTAssertLessThan(abs(more.midY - completion.midY), 6, context)
                    XCTAssertGreaterThanOrEqual(more.minX, completion.minX, context)
                    XCTAssertLessThan(back.minY, height / 2, context)
                    XCTAssertTrue(lines.contains { $0.text.contains("garden") }, context)
                    XCTAssertFalse(lines.contains { $0.text.contains("Restart") || $0.text.contains("Recover audio") }, context)
                }
            }
        }
        for name in pageBrightness.keys where name.hasSuffix("-dark") {
            let light = name.replacingOccurrences(of: "-dark", with: "-light")
            XCTAssertLessThan(try XCTUnwrap(pageBrightness[name]), try XCTUnwrap(pageBrightness[light]), name)
        }
        await model.close()
    }

    func testMoreMenuListsRestartAlwaysAndRecoverAudioOnlyDuringAFault() async throws {
        let model = paneModel()
        for fault in [false, true] {
            setFault(fault, on: model)
            for scheme in [ColorScheme.light, .dark] {
                let items = WiltedMacHeadless.playerActions(model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(WiltedTheme.color(.page, scheme: scheme))
                    .environment(\.colorScheme, scheme)
                let size = CGSize(width: 410, height: 490)
                let lines = try WiltedMacHeadless.recognizedText(items, size: size)
                let context = "\(scheme)/fault=\(fault): \(lines)"
                XCTAssertTrue(lines.contains { $0.contains("Restart") }, context)
                XCTAssertEqual(lines.contains { $0.contains("Recover audio") }, fault, context)
                XCTAssertFalse(lines.contains { $0.contains("Speed") || $0.replacingOccurrences(of: " ", with: "").contains("Markcompleted") }, context)
                try keep(WiltedMacHeadless.render(items, size: size),
                         name: "now-playing-more-items-\(fault ? "fault" : "rest")-\(scheme == .dark ? "dark" : "light")")
                XCTAssertTrue(lines.contains { $0.contains("Notes") }, context)
                XCTAssertTrue(lines.contains { $0.contains("Share") }, context)
            }
        }
        await model.close()
    }

    /// Host the app's actual command beside the live transport to catch duplicate dispatch.
    func testCommandRRestartsOnceWhileTheMoreMenuIsClosed() async throws {
        let (model, _, episode) = makePlaybackCommandModel()
        await loadPausedThroughOwner(model, episode)
        let log = WiltedMacCommandLog()
        model.installPlaybackCommandHookForTesting { log.kinds.append($0.kind) }
        let window = offscreenWindow(for: VStack {
            WiltedMacRestartCommand(model: model)
            WiltedMacCompactPlayer(model: model)
        })
        let issued = model.playbackCommands.generation
        let keyDown = try commandR(window)
        let deadline = ContinuousClock.now + .seconds(5)
        var handled = window.performKeyEquivalent(with: keyDown)
        while !handled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            handled = window.performKeyEquivalent(with: keyDown)
        }
        XCTAssertTrue(handled, "Cmd-R is handled with More closed")
        await model.waitForPlaybackOperationForTesting()
        XCTAssertEqual(model.playbackCommands.generation - issued, 1, "one binding, one restart")
        XCTAssertEqual(log.kinds, [.restart])
        window.close()
        await model.close()
    }

    // MARK: - Fixtures

    private func paneModel() -> WiltedMacModel {
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("now-playing-controls"),
                                   preferences: WiltedMacTestPreferences.ephemeral())
        model.setTextScale(.standard)
        model.installPlaybackStateForTesting(episode: episode, isPlaying: true, position: 90, duration: 1482)
        model.playbackRate = 1.25
        let passages = [
            "Welcome to Field Notes. Today we visit the machines that keep the field office quiet.",
            "A small pump moves water through the garden. Its steady rhythm is easy to miss until the room falls silent.",
            "We stop beside the old workbench and listen. Ada explains how a few careful changes reduced the noise."
        ]
        model.currentTranscript = WiltedMacTranscript(availability: .available, text: passages.joined(separator: "\n\n"),
            cues: passages.enumerated().map { index, text in
                WiltedMacTranscriptCue(id: index, startSeconds: Double(index * 75),
                                      endSeconds: Double((index + 1) * 75), text: text, speaker: "Host")
            }, timingSource: "Synthetic fixture")
        return model
    }

    private let episode = WiltedMacEpisode(
        id: "controls-quiet-machines", title: "Quiet Machines", feedTitle: "Field Notes",
        summary: "A walk through the machines that keep the field office quiet.",
        notes: WiltedMacModel.fixtureEpisodeNotes, artworkURL: nil,
        releasedAt: Date(timeIntervalSince1970: 1_699_827_200), durationSeconds: 1482,
        playbackSeconds: 90, downloadState: .completed, preparationState: .prepared(summary: "Ready"))

    /// An audio route fault stops playback and reports the failed recovery, which is when Recover audio exists.
    private func setFault(_ fault: Bool, on model: WiltedMacModel) {
        model.installPlaybackStateForTesting(episode: episode, isPlaying: !fault, position: 90, duration: 1482)
        model.audioRouteFault = fault
        model.playbackError = fault ? WiltedMacPlaybackCopy.routeFailed : nil
    }

    /// An offscreen window hosting `view`; it is never ordered in, so nothing reaches the screen.
    private func offscreenWindow<V: View>(for view: V) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 740),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return window
    }

    private func commandR(_ window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
            isARepeat: false, keyCode: 15))
    }

    /// Text Vision reads from `view` drawn at exactly `size`, each line with its frame in the view's points.
    /// The view is drawn at 2x inside a margin, because Vision misses text that touches the image edge.
    private func recognizedFrames<V: View>(_ view: V, size: CGSize) throws -> [(text: String, frame: CGRect)] {
        let margin: CGFloat = 24
        let scale = 2
        let canvas = CGSize(width: size.width + margin * 2, height: size.height + margin * 2)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .padding(margin).background(Color.white))
        host.frame = NSRect(origin: .zero, size: canvas)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(canvas.width) * scale, pixelsHigh: Int(canvas.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bitmapFormat: [], bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = canvas
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.004
        let handler = VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage))
        var requests = [request]
        if size.width >= 1280 {
            // The transport icons can merge with the adjacent rate into one OCR token.
            let rate = VNRecognizeTextRequest()
            rate.recognitionLevel = .accurate
            rate.usesLanguageCorrection = false
            rate.minimumTextHeight = 0.004
            rate.regionOfInterest = CGRect(x: 0.535, y: 0.86, width: 0.081, height: 0.12)
            requests.append(rate)
        }
        try handler.perform(requests)
        return requests.flatMap { request in
            let region = request.regionOfInterest
            return (request.results ?? []).compactMap { observation -> (String, CGRect)? in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let box = observation.boundingBox
                let x = region.minX + region.width * box.minX
                let y = region.minY + region.height * box.maxY
                let frame = CGRect(x: x * canvas.width - margin, y: (1 - y) * canvas.height - margin,
                                   width: box.width * region.width * canvas.width,
                                   height: box.height * region.height * canvas.height)
                return (text, frame)
            }
        }
    }

    /// Attaches the render and, when `WILTED_WALKTHROUGH_CAPTURE_DIR` is set, writes it there for review.
    private func keep(_ bitmap: NSBitmapImageRep, name: String) throws {
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let directory = ProcessInfo.processInfo.environment["WILTED_WALKTHROUGH_CAPTURE_DIR"] else { return }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try png.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
    }
}

/// The playback commands a test saw admitted, in order.
@MainActor
private final class WiltedMacCommandLog {
    var kinds: [WiltedMacPlaybackCommandKind] = []
}
