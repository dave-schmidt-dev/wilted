import AppKit
import SwiftUI
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedLoadingMotifTests: XCTestCase {
    // Independent transcription of the immutable owner-approved 2026-10-12
    // docs/motifs/2026-10-12/assets/loading-larder-serpentine-{20,64}-template.svg.
    // The integration gate intentionally does not stage docs/. These constants
    // are reference input, not snapshots generated from the implementation.
    private let approvedOutline: [[CGFloat]] = [
        [0,17,8], [1,47,8], [2,50,8,50,11], [1,50,24], [2,50,27,47,27],
        [1,17,27], [2,14,27,14,30], [1,14,38], [2,14,41,17,41],
        [1,47,41], [2,50,41,50,44], [1,50,53], [2,50,56,47,56],
        [1,17,56], [2,14,56,14,53], [1,14,11], [2,14,8,17,8], [3]
    ]
    private let approvedShelves: [[CGFloat]] = [
        [0,14,27], [1,50,27], [0,14,41], [1,50,41], [0,32,8], [1,32,56],
        [0,27,17], [1,27,22], [0,37,17], [1,37,22], [0,21,33], [1,28,33],
        [0,36,33], [1,44,33], [0,21,47], [1,28,47], [0,36,47], [1,44,47]
    ]
    private let sampleTimes = [0.0, 0.2, 0.4, 0.8, 1.2, 1.55, 1.599, 1.6]
    private let reducedMotionTimes: Set<Double> = [0.0, 0.8]

    func testExactApprovedNativeGeometryAndStrokesForBothSizes() {
        for size in WiltedLoadingMotifSize.allCases {
            let geometry = WiltedLoadingMotifGeometry(size: size)
            let scale = size.rawValue / 64
            XCTAssertEqual(elements(geometry.outline, dividedBy: scale), approvedOutline)
            XCTAssertEqual(elements(geometry.shelves, dividedBy: scale), approvedShelves)
            let referenceFrame = Path(roundedRect: CGRect(x: 14 * scale, y: 8 * scale,
                                                         width: 36 * scale, height: 48 * scale),
                                      cornerSize: CGSize(width: 3 * scale, height: 3 * scale))
            XCTAssertEqual(elements(geometry.frame), elements(referenceFrame))
            XCTAssertEqual(geometry.shelfStrokeWidth / scale, size == .compact ? 3 : 2.3, accuracy: 0.000001)
            XCTAssertEqual(geometry.traceStrokeWidth / scale, 2.8, accuracy: 0.000001)
            // Independently integrate the approved quadratic reference at higher
            // resolution to catch a missing straight segment or corner.
            XCTAssertEqual(geometry.length / scale, approvedLength(), accuracy: 0.0001)
        }
        XCTAssertEqual(WiltedLoadingMotifSize.compact.rawValue, 20)
        XCTAssertEqual(WiltedLoadingMotifSize.regular.rawValue, 64)
    }

    func testExactApprovedLinearMotionOpacityAndLeafColors() throws {
        XCTAssertEqual(WiltedLoadingMotifGeometry.cycle, 1.6)
        XCTAssertEqual(WiltedLoadingMotifGeometry.dashFraction, 0.18)
        XCTAssertEqual(WiltedLoadingMotifGeometry.shelfOpacity, 0.58)
        XCTAssertEqual(WiltedLoadingMotifGeometry.traceOpacity, 0.98)
        for time in sampleTimes {
            XCTAssertEqual(WiltedLoadingMotifGeometry.phase(at: time),
                           CGFloat(time == 1.6 ? 0 : time / 1.6), accuracy: 0.000001)
        }
        XCTAssertEqual(WiltedLoadingMotifGeometry.phase(at: -1), 0)
        XCTAssertEqual(WiltedLoadingMotifGeometry.phase(at: .nan), 0)
        for (scheme, expected) in [(ColorScheme.light, [77.0,107,34]), (.dark, [127.0,212,140])] {
            let color = try XCTUnwrap(NSColor(WiltedLoadingMotifGeometry.ink(scheme)).usingColorSpace(.sRGB))
            for (actual, channel) in zip([color.redComponent, color.greenComponent, color.blueComponent], expected) {
                XCTAssertEqual(actual * 255, CGFloat(channel), accuracy: 0.001)
            }
        }
    }

    func testNativeSampledFramesAndStrictReducedMotionSettledEquality() throws {
        for size in WiltedLoadingMotifSize.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let zero = try render(size: size, scheme: scheme, elapsed: 0, reduced: false, retainEvidence: true)
                let zeroPixels = rgba(zero)
                for time in sampleTimes {
                    let frame = try render(size: size, scheme: scheme, elapsed: time, reduced: false,
                                           retainEvidence: time == 0.8)
                    if time == 0 || time == 1.6 {
                        assertChannels(frame, equalTo: zero, expectedPixels: zeroPixels, tolerance: 2)
                    } else {
                        XCTAssertNotEqual(rgba(frame), zeroPixels, "dash travels at \(time), \(size), \(scheme)")
                    }
                    // Reduced motion ignores elapsed time: the settled frame at the start and in the
                    // middle of the cycle is enough to show it.
                    guard reducedMotionTimes.contains(time) else { continue }
                    let reduced = try render(size: size, scheme: scheme, elapsed: time, reduced: true,
                                             retainEvidence: time == 0)
                    assertChannels(reduced, equalTo: zero, expectedPixels: zeroPixels, tolerance: 2)
                }
            }
        }
    }

    func testShelfIntersectionsUseGroupOpacityBeforeTrace() throws {
        // Away from the phase-zero trace, the center shelf intersection must
        // carry one .58 layer, rather than two independently translucent strokes.
        for scheme in [ColorScheme.light, .dark] {
            let bitmap = try render(size: .regular, scheme: scheme, elapsed: 0, reduced: true)
            let intersection = try XCTUnwrap(bitmap.colorAt(x: 32 * 3, y: 27 * 3)?.usingColorSpace(.sRGB))
            let shelf = try XCTUnwrap(bitmap.colorAt(x: 32 * 3, y: 35 * 3)?.usingColorSpace(.sRGB))
            for (first, second) in zip([intersection.redComponent, intersection.greenComponent, intersection.blueComponent],
                                       [shelf.redComponent, shelf.greenComponent, shelf.blueComponent]) {
                XCTAssertEqual(first * 255, second * 255, accuracy: 2)
            }
        }
    }

    func testExistingCompactCallersUseNative20AndNoProgressArtwork() throws {
        let compactPlayer = try WiltedMacHeadless.viewSource("WiltedMacPlayerContent+Sections.swift")
        XCTAssertTrue(compactPlayer.contains("WiltedLoadingMotif(size: .compact)"))
        XCTAssertFalse(compactPlayer.contains(".scaleEffect(0.24)"))
    }

    func testTraceMovesOnlyWithoutReduceMotionAndOutsideAutomation() {
        XCTAssertTrue(WiltedLoadingMotif.animates(reduceMotion: false, frozen: false))
        XCTAssertFalse(WiltedLoadingMotif.animates(reduceMotion: true, frozen: false), "Reduce Motion settles the trace")
        XCTAssertFalse(WiltedLoadingMotif.animates(reduceMotion: false, frozen: true), "captures never depend on timing")
        XCTAssertFalse(WiltedLoadingMotif.animates(reduceMotion: true, frozen: true))
        XCTAssertTrue(WiltedLoadingMotif.isAutomation(
            arguments: [], environment: ["XCTestConfigurationFilePath": "host.xctestconfiguration"]))
        XCTAssertTrue(WiltedLoadingMotif.isAutomation(arguments: ["--wilted-ui-fixture-ready"], environment: [:]))
        XCTAssertTrue(WiltedLoadingMotif.isAutomation(arguments: ["--wilted-library-root-fixture"], environment: [:]))
        XCTAssertFalse(WiltedLoadingMotif.isAutomation(
            arguments: ["/Applications/Wilted.app/Contents/MacOS/Wilted", "-ApplePersistenceIgnoreState", "YES"],
            environment: ["HOME": "/Users/listener"]))
        XCTAssertTrue(WiltedLoadingMotif.frozenForAutomation, "this unit-test host renders the pixel baselines")
    }

    func testLiveIndicatorHoldsTheSettledFrameInATestHost() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let settled = try render(size: .compact, scheme: scheme, elapsed: 0, reduced: true)
            let settledPixels = rgba(settled)
            XCTAssertFalse(settledPixels.isEmpty)
            let first = try renderLive(scheme: scheme)
            let firstPixels = rgba(first)
            XCTAssertFalse(firstPixels.isEmpty)
            try await Task.sleep(nanoseconds: 300_000_000)
            // ImageRenderer can round a few edge channels by 1 between identical renders; 300ms of real motion
            // moves the dash and changes channels far past this tolerance, as the guard below shows.
            assertChannels(try renderLive(scheme: scheme), equalTo: first,
                           expectedPixels: firstPixels, tolerance: 2)
            assertChannels(first, equalTo: settled, expectedPixels: settledPixels, tolerance: 2)
            let moved = try render(size: .compact, scheme: scheme, elapsed: 0.3, reduced: false)
            let movedPixels = rgba(moved)
            XCTAssertEqual(movedPixels.count, settledPixels.count)
            XCTAssertGreaterThan(maximumDelta(movedPixels, settledPixels), 2,
                                 "300ms of motion would exceed the tolerance")
        }
    }

    func testEveryIndeterminateSpinnerIsTheMotifExceptTheListedNativeOnes() throws {
        XCTAssertEqual(indeterminateProgressViewCount(in: "ProgressView()"), 1)
        XCTAssertEqual(indeterminateProgressViewCount(in: #"ProgressView("Loading article feeds…")"#), 1)
        XCTAssertEqual(indeterminateProgressViewCount(in: "ProgressView(progress)"), 1)
        XCTAssertEqual(indeterminateProgressViewCount(in: "ProgressView { Text(\"Loading\") }"), 1)
        XCTAssertEqual(indeterminateProgressViewCount(in: "ProgressView(value: fraction)"), 0)

        let root = WiltedMacHeadless.sourceRoot()
        let native: [String: Int] = [
            // Owner-documented: an active Feeds refresh keeps native progress beside Cancel (README).
            "WiltedMac/Views/WiltedMacFeedsView.swift": 1,
            // Under the Cancel glyph in the iPhone download ring, where the larder art would collide with it.
            "WiltediOS/Library/LibraryRowControls.swift": 1,
            // The UI-test fixture's own loading marker, not app UI.
            "WiltediOS/Library/LibraryUITestFixture.swift": 1
        ]
        var found: [String: Int] = [:]
        for directory in ["Shared", "WiltedMac", "WiltediOS"] {
            let files = FileManager.default.enumerator(at: root.appendingPathComponent(directory),
                                                       includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
            for file in files where file.pathExtension == "swift" {
                let count = indeterminateProgressViewCount(in: try String(contentsOf: file, encoding: .utf8))
                if count > 0 { found["\(directory)/" + file.path.components(separatedBy: "/\(directory)/").last!] = count }
            }
        }
        XCTAssertEqual(found, native)
    }

    func testLabelledHeadlineAndDynamicShareWaitsRetainVisibleTextAndIdentifiers() throws {
        let headlineSheet = try WiltedMacHeadless.viewSource("WiltedMacHeadlineSourceSheet.swift")
        XCTAssertEqual(indeterminateProgressViewCount(in: headlineSheet), 0)
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: "WiltedLoadingMotif(size: .compact)", in: headlineSheet), 2)
        XCTAssertTrue(headlineSheet.contains(#"Text("Loading article feeds…")"#))
        XCTAssertTrue(headlineSheet.contains(#".accessibilityIdentifier("wilted-reports-headline-sources-loading")"#))
        XCTAssertTrue(headlineSheet.contains(#"Text("Adding headline feed…")"#))
        XCTAssertTrue(headlineSheet.contains(#".accessibilityIdentifier("wilted-reports-headline-feed-progress")"#))

        let shareComposer = try WiltedMacHeadless.viewSource("WiltedMacShareComposer.swift")
        XCTAssertEqual(indeterminateProgressViewCount(in: shareComposer), 0)
        XCTAssertTrue(shareComposer.contains("WiltedLoadingMotif(size: .compact)"))
        XCTAssertTrue(shareComposer.contains("Text(progress).fixedSize(horizontal: false, vertical: true)"))
        XCTAssertTrue(shareComposer.contains(#".accessibilityIdentifier("wilted-share-summary-progress")"#))
        XCTAssertTrue(shareComposer.contains(#".accessibilityIdentifier("wilted-share-summary-cancel")"#))

        let feeds = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        let headerStart = try XCTUnwrap(feeds.range(of: "private var refreshHeader"))
        let settingsStart = try XCTUnwrap(feeds.range(
            of: "private var feedManagement", range: headerStart.upperBound..<feeds.endIndex))
        let header = String(feeds[headerStart.lowerBound..<settingsStart.lowerBound])
        XCTAssertEqual(indeterminateProgressViewCount(in: header), 1)
        XCTAssertTrue(header.contains(#".accessibilityIdentifier("wilted-podcast-refresh-progress")"#))
        XCTAssertTrue(feeds.contains(#"WiltedLoadingMotif(size: .compact, label: "Loading feed settings")"#))
        XCTAssertTrue(feeds.contains(#".accessibilityIdentifier("wilted-feed-settings-loading")"#))
    }

    func testRunningFractionlessPrepareAgainRowRendersCompactMotifAndKeepsPlayStopVisible() throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("prepare-again-motif-row"),
            preferences: WiltedMacTestPreferences.ephemeral())
        model.setTextScale(.standard)
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let episode = WiltedMacEpisode(
            id: "prepare-again-ready", title: "Evening garden report with a long title",
            feedTitle: "Garden Radio", summary: "", artworkURL: nil, releasedAt: published,
            durationSeconds: 3_723, playbackSeconds: 0,
            downloadState: .completed, preparationState: .prepared(summary: "Ready"))
        model.installEpisodeForTesting(episode)

        let width = WiltedMacShellLayout.windowMinimumWidth(scale: .standard) - WiltedMacShellLayout.railWidth
        let size = CGSize(width: width, height: 220)
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        func row() -> some View {
            larder.larderRow(episode, position: 1, count: 1, showsGroupName: false)
                .environment(\.wiltedTextScale, .standard)
        }

        let running = WiltedMacPrepareAgainRow(phase: .preparing)
        let idleBitmap = try WiltedMacHeadless.render(row(), size: size, scale: 2)
        model.prepareAgainRows = [episode.id: running]
        let bitmap = try WiltedMacHeadless.render(row(), size: size, scale: 2)

        let attachment = XCTAttachment(
            data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
            uniformTypeIdentifier: "public.png")
        attachment.name = "prepare-again-fractionless-running-\(Int(width))"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertEqual(WiltedMacModel.larderGroup(for: episode), .playable)
        XCTAssertTrue(running.isRunning)
        XCTAssertNil(running.fraction)
        XCTAssertEqual(bitmap.pixelsWide, Int(width * 2))
        XCTAssertEqual(bitmap.pixelsHigh, Int(size.height * 2))

        let lines = try WiltedMacHeadless.recognizedLines(in: bitmap, readEnglish: true)
        let text = lines.map(\.text).joined(separator: " ")
        XCTAssertTrue(text.contains("Evening"), text)
        XCTAssertTrue(text.contains("Garden Radio") && text.contains("1h 02m"), text)
        XCTAssertTrue(text.contains(published.formatted(date: .numeric, time: .omitted)), text)
        XCTAssertTrue(text.contains("Removing ads") && text.contains("current engine"), text)

        let source = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        let start = try XCTUnwrap(source.range(of: "private func prepareAgainStatus"))
        let end = try XCTUnwrap(source.range(
            of: "func preparationFailureCause", range: start.upperBound..<source.endIndex))
        let statusSource = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(statusSource.contains("WiltedLoadingMotif(size: .compact)"))
        XCTAssertTrue(statusSource.contains("Button { model.cancelEpisodePreparation(episode) } label:"))
        XCTAssertTrue(statusSource.contains(#".accessibilityLabel("Stop preparing \(episode.title) again")"#))
        XCTAssertTrue(statusSource.contains(#".accessibilityIdentifier("wilted-larder-stop-\(episode.id)")"#))

        let nextStepStart = try XCTUnwrap(source.range(of: "@ViewBuilder func nextStepContents("))
        let nextStepEnd = try XCTUnwrap(source.range(
            of: "private struct WiltedMacLarderNextStepControl",
            range: nextStepStart.upperBound..<source.endIndex))
        let nextStepSource = String(source[nextStepStart.lowerBound..<nextStepEnd.lowerBound])
        XCTAssertTrue(nextStepSource.contains("Button { model.playLarderEpisode(episode) } label:"))
        XCTAssertTrue(nextStepSource.contains(
            #".accessibilityLabel(opening ? "Opening \(episode.title)" : "Play \(episode.title) now")"#))
        XCTAssertTrue(nextStepSource.contains(#".accessibilityIdentifier("wilted-larder-play-\(episode.id)")"#))

        let runningPixels = rgba(bitmap), idlePixels = rgba(idleBitmap)
        XCTAssertEqual(runningPixels.count, bitmap.pixelsWide * bitmap.pixelsHigh * 4)
        XCTAssertEqual(idlePixels.count, idleBitmap.pixelsWide * idleBitmap.pixelsHigh * 4)

        // This standard-size fixture renders at 2x. The mark follows the artwork, while
        // Play and Stop move with the action slots at the trailing edge of the row.
        let middle = bitmap.pixelsHigh / 2
        let playCenter = bitmap.pixelsWide - 256
        let stopCenter = playCenter - 228
        let motifX = 136..<188, motifY = (middle + 22)..<(middle + 86)
        let motifPixels = matchingPixels(in: runningPixels, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                                         columns: motifX, yTop: motifY, matching: isLeafPixel)
        let motifBounds = try XCTUnwrap(pixelBounds(motifPixels), "compact motif is absent beside the running status")
        XCTAssertGreaterThanOrEqual(motifPixels.count, 20, "compact motif has meaningful green ink")
        XCTAssertTrue(isMeasuredInk(motifPixels, center: CGPoint(x: 162, y: middle + 54),
                                    width: 8...54, height: 8...54, tolerance: 22),
                      "compact motif bounds \(motifBounds) are outside its measured slot")
        let idleMotif = matchingPixels(in: idlePixels, width: idleBitmap.pixelsWide, height: idleBitmap.pixelsHigh,
                                       columns: motifX, yTop: motifY, matching: isLeafPixel)
        XCTAssertGreaterThan(motifPixels.count, idleMotif.count + 20,
                             "running state adds compact green ink; idle count=\(idleMotif.count)")

        let stopX = (stopCenter - 20)..<(stopCenter + 20), stopY = (middle + 34)..<(middle + 78)
        let stopPixels = matchingPixels(in: runningPixels, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                                        columns: stopX, yTop: stopY, matching: isDarkPixel)
        let stopBounds = try XCTUnwrap(pixelBounds(stopPixels), "Stop glyph is absent beside the running status")
        XCTAssertGreaterThanOrEqual(stopPixels.count, 12, "Stop slot contains meaningful dark glyph ink")
        XCTAssertTrue(isMeasuredInk(stopPixels, center: CGPoint(x: stopCenter, y: middle + 55),
                                    width: 7...38, height: 7...38, tolerance: 20),
                      "Stop glyph bounds \(stopBounds) are outside its measured slot")
        let idleStop = matchingPixels(in: idlePixels, width: idleBitmap.pixelsWide, height: idleBitmap.pixelsHigh,
                                      columns: stopX, yTop: stopY, matching: isDarkPixel)
        XCTAssertLessThan(idleStop.count, 8, "idle row retains no visible Stop glyph; count=\(idleStop.count)")

        // Play is a light triangle inset in a 32-point leaf disc. Measure both separately:
        // dark ink would measure the background and white outside the disc is not a glyph.
        let discX = (playCenter - 42)..<(playCenter + 42), discY = (middle - 40)..<(middle + 44)
        for pixels in [runningPixels, idlePixels] {
            let disc = matchingPixels(in: pixels, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                                      columns: discX, yTop: discY, matching: isLeafPixel)
            XCTAssertTrue(isMeasuredInk(disc, center: CGPoint(x: playCenter, y: middle + 2),
                                        width: 61...66, height: 61...66, tolerance: 3))
            XCTAssertGreaterThan(disc.count, 2_700)
        }
        let playX = (playCenter - 20)..<(playCenter + 20), playY = (middle - 18)..<(middle + 22)
        let triangle: (UInt8, UInt8, UInt8, UInt8) -> Bool = { r, g, b, a in
            a > 220 && min(r, g, b) > 210
        }
        let playPixels = matchingPixels(in: runningPixels, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                                        columns: playX, yTop: playY, matching: triangle)
        let playBounds = try XCTUnwrap(pixelBounds(playPixels), "Play glyph is absent from its action slot")
        XCTAssertGreaterThanOrEqual(playPixels.count, 65, "Play slot contains a visible light glyph")
        XCTAssertTrue(isMeasuredInk(playPixels, center: CGPoint(x: playCenter, y: middle + 2),
                                    width: 10...24, height: 12...26, tolerance: 4),
                      "Play glyph bounds \(playBounds) are outside its measured slot")
        let idlePlayPixels = matchingPixels(in: idlePixels, width: idleBitmap.pixelsWide, height: idleBitmap.pixelsHigh,
                                            columns: playX, yTop: playY, matching: triangle)
        let idlePlayBounds = try XCTUnwrap(pixelBounds(idlePlayPixels), "idle row lost its visible Play glyph")
        XCTAssertGreaterThanOrEqual(idlePlayPixels.count, 12, "idle Play remains visible")
        XCTAssertLessThanOrEqual(abs(playPixels.count - idlePlayPixels.count), max(8, playPixels.count / 4),
                                 "Play glyph ink count agrees with idle")
        XCTAssertLessThanOrEqual(abs(playBounds.width - idlePlayBounds.width), 3,
                                 "Play glyph width agrees with idle")
        XCTAssertLessThanOrEqual(abs(playBounds.height - idlePlayBounds.height), 3,
                                 "Play glyph height agrees with idle")
        XCTAssertLessThanOrEqual(abs(playBounds.midX - idlePlayBounds.midX), 3,
                                 "Play glyph stays in the same horizontal slot")
        XCTAssertLessThan(motifBounds.maxX, stopBounds.minX,
                          "compact motif and Stop ink remain in separate row regions")
        XCTAssertLessThan(stopBounds.maxX, playBounds.minX,
                          "Stop and Play ink remain in separate row regions")
        for (bounds, columns, rows) in [(motifBounds, motifX, motifY), (stopBounds, stopX, stopY),
                                        (playBounds, playX, playY), (idlePlayBounds, playX, playY)] {
            let slot = CGRect(x: columns.lowerBound, y: rows.lowerBound, width: columns.count, height: rows.count)
            XCTAssertTrue(slot.insetBy(dx: 1, dy: 1).contains(bounds), "Clipped glyph \(bounds) in \(slot)")
        }
    }

    private static let indeterminateProgressPattern = try! NSRegularExpression(
        pattern: #"\bProgressView\s*(?:\((?!\s*(?:value|timerInterval)\s*:)|\{)"#
    )

    private func indeterminateProgressViewCount(in source: String) -> Int {
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        return Self.indeterminateProgressPattern.numberOfMatches(in: source, range: range)
    }

    private func renderLive(scheme: ColorScheme) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: WiltedLoadingMotif(size: .compact)
            .environment(\.colorScheme, scheme)
            .background(WiltedLoadingMotifGeometry.surface(scheme)))
        renderer.scale = 8
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        XCTAssertEqual(bitmap.pixelsWide, Int(WiltedLoadingMotifSize.compact.rawValue * renderer.scale))
        XCTAssertEqual(bitmap.pixelsHigh, Int(WiltedLoadingMotifSize.compact.rawValue * renderer.scale))
        return bitmap
    }

    private func matchingPixels(
        in pixels: [UInt8], width: Int, height: Int, columns: Range<Int>, yTop: Range<Int>,
        matching predicate: (UInt8, UInt8, UInt8, UInt8) -> Bool
    ) -> [CGPoint] {
        guard pixels.count == width * height * 4 else { return [] }
        var matches: [CGPoint] = []
        for y in yTop where (0..<height).contains(y) {
            for column in columns where (0..<width).contains(column) {
                let offset = (y * width + column) * 4
                if predicate(pixels[offset], pixels[offset + 1], pixels[offset + 2], pixels[offset + 3]) {
                    matches.append(CGPoint(x: column, y: y))
                }
            }
        }
        return matches
    }

    private func pixelBounds(_ pixels: [CGPoint]) -> CGRect? {
        guard let first = pixels.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in pixels.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    private func isMeasuredInk(
        _ pixels: [CGPoint], center: CGPoint, width: ClosedRange<CGFloat>, height: ClosedRange<CGFloat>,
        tolerance: CGFloat
    ) -> Bool {
        guard let bounds = pixelBounds(pixels) else { return false }
        return width.contains(bounds.width) && height.contains(bounds.height)
            && abs(bounds.midX - center.x) <= tolerance && abs(bounds.midY - center.y) <= tolerance
    }

    private func isLeafPixel(_ red: UInt8, _ green: UInt8, _ blue: UInt8, _ alpha: UInt8) -> Bool {
        alpha > 32 && Int(green) - Int(blue) > 20 && Int(green) - Int(red) > 8
    }

    private func isDarkPixel(_ red: UInt8, _ green: UInt8, _ blue: UInt8, _ alpha: UInt8) -> Bool {
        alpha > 80 && max(red, max(green, blue)) < 180
    }

    private func elements(_ path: Path, dividedBy scale: CGFloat = 1) -> [[CGFloat]] {
        var result: [[CGFloat]] = []
        path.forEach { element in
            switch element {
            case let .move(to: p): result.append([0,p.x / scale,p.y / scale])
            case let .line(to: p): result.append([1,p.x / scale,p.y / scale])
            case let .quadCurve(to: p, control: c): result.append([2,c.x / scale,c.y / scale,p.x / scale,p.y / scale])
            case .closeSubpath: result.append([3])
            case let .curve(to: p, control1: c1, control2: c2):
                result.append([4,c1.x / scale,c1.y / scale,c2.x / scale,c2.y / scale,p.x / scale,p.y / scale])
            }
        }
        return result
    }

    private func approvedLength() -> CGFloat {
        var length: CGFloat = 0
        var current = CGPoint.zero
        var first = CGPoint.zero
        for command in approvedOutline {
            switch command[0] {
            case 0:
                current = CGPoint(x: command[1], y: command[2]); first = current
            case 1:
                let end = CGPoint(x: command[1], y: command[2])
                length += hypot(end.x - current.x, end.y - current.y); current = end
            case 2:
                let control = CGPoint(x: command[1], y: command[2])
                let end = CGPoint(x: command[3], y: command[4])
                let start = current
                for sample in 1...4096 {
                    let t = CGFloat(sample) / 4096, u = 1 - t
                    let next = CGPoint(x: u*u*start.x + 2*u*t*control.x + t*t*end.x,
                                       y: u*u*start.y + 2*u*t*control.y + t*t*end.y)
                    length += hypot(next.x - current.x, next.y - current.y); current = next
                }
            default:
                length += hypot(first.x - current.x, first.y - current.y); current = first
            }
        }
        return length
    }

    /// Native RGBA comparison domain: exactly20×20 at8× or64×64 at3×,
    /// opaque app surface, sRGB. Package contact strips are visual references;
    /// these tests do not claim native-vs-browser whole-image PNG equality.
    private func render(size: WiltedLoadingMotifSize, scheme: ColorScheme,
                        elapsed: Double, reduced: Bool, retainEvidence: Bool = false) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: WiltedLoadingMotifMark(
            size: size, elapsed: elapsed, reduceMotion: reduced, scheme: scheme)
            .background(WiltedLoadingMotifGeometry.surface(scheme)))
        renderer.scale = size == .compact ? 8 : 3
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        XCTAssertEqual(bitmap.pixelsWide, Int(size.rawValue * renderer.scale))
        XCTAssertEqual(bitmap.pixelsHigh, Int(size.rawValue * renderer.scale))
        if retainEvidence {
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            attachment.name = "serpentine-\(Int(size.rawValue))-\(scheme)-\(elapsed)-reduced-\(reduced)"
            attachment.lifetime = .keepAlways; add(attachment)
        }
        return bitmap
    }

    private func rgba(_ bitmap: NSBitmapImageRep) -> [UInt8] {
        WiltedMacHeadless.rgba8Pixels(of: bitmap, colorSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()) ?? []
    }

    private func assertChannels(_ actual: NSBitmapImageRep, equalTo expected: NSBitmapImageRep,
                                expectedPixels second: [UInt8], tolerance: Int,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(actual.pixelsWide, 0, file: file, line: line)
        XCTAssertGreaterThan(actual.pixelsHigh, 0, file: file, line: line)
        XCTAssertEqual(actual.pixelsWide, expected.pixelsWide, file: file, line: line)
        XCTAssertEqual(actual.pixelsHigh, expected.pixelsHigh, file: file, line: line)
        let first = rgba(actual)
        XCTAssertFalse(first.isEmpty, file: file, line: line)
        XCTAssertEqual(first.count, actual.pixelsWide * actual.pixelsHigh * 4, file: file, line: line)
        XCTAssertEqual(first.count, second.count, file: file, line: line)
        XCTAssertLessThanOrEqual(maximumDelta(first, second), tolerance, "native settled/frame0 RGBA maximum channel delta",
                                 file: file, line: line)
    }

    private func maximumDelta(_ first: [UInt8], _ second: [UInt8]) -> Int {
        zip(first, second).map { abs(Int($0) - Int($1)) }.max() ?? 0
    }
}
