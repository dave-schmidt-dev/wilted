import SwiftUI
import Combine
import UIKit
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryLoadingMotifTests: XCTestCase {
    func testLocalReadinessCompletesWithoutNetworkAndIsObservable() async throws {
        let fixture = try LibraryViewFixture()
        defer { fixture.tearDown() }
        let model = LibraryAppModel(transport: UnavailableLibraryTransport(reason: "Offline fixture"),
                                    store: InMemoryLibraryStore(), deviceID: "motif-phone",
                                    mediaCache: fixture.cache, preferences: fixture.defaults,
                                    ownPositionsURL: fixture.scratch.appendingPathComponent("positions.json"))
        XCTAssertFalse(model.localStateLoaded)
        var readiness: [Bool] = []
        let observation = model.$localStateLoaded.sink { readiness.append($0) }
        await model.loadLocalState()
        XCTAssertTrue(model.localStateLoaded)
        XCTAssertEqual(readiness, [false, true])
        XCTAssertNil(model.errorMessage, "local readiness does not require cloud transport")
        withExtendedLifetime(observation) {}
    }

    func testRootGatesOnlyLocalReadinessAndRetainsExistingSyncErrors() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WiltediOS/Library/LibraryListView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(source.contains("if !model.larderReady"), "the saved rows show while the audio is checked (W-INV-040)")
        XCTAssertTrue(source.contains("WiltedLoadingMotif()"))
        XCTAssertEqual(source.components(separatedBy: "Text(\"Opening your larder…\")").count - 1, 1)
        XCTAssertTrue(source.contains(".task { await runtime.start() }"))
        XCTAssertTrue(source.contains("if let banner = model.syncBanner"))
        XCTAssertTrue(source.contains("model.recoverFromAccountChange()"), "existing recovery action stays available")
        let motif = try String(contentsOf: url.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Shared/WiltedLoadingMotif.swift"), encoding: .utf8)
        XCTAssertTrue(motif.contains(".accessibilityHidden(true)"), "the adjacent status is the one accessible wait")
        XCTAssertFalse(motif.contains(".accessibilityValue("), "indeterminate art never announces a percentage")
    }

    func testReduceMotionAndFixtureLaunchesSettleTheTrace() {
        XCTAssertTrue(WiltedLoadingMotif.animates(reduceMotion: false, frozen: false))
        XCTAssertFalse(WiltedLoadingMotif.animates(reduceMotion: true, frozen: false), "Reduce Motion settles the trace")
        XCTAssertFalse(WiltedLoadingMotif.animates(reduceMotion: false, frozen: true), "captures never depend on timing")
        XCTAssertTrue(WiltedLoadingMotif.isAutomation(
            arguments: ["--wilted-library-root-fixture", "--wilted-library-root-scenario=pixel"], environment: [:]))
        XCTAssertFalse(WiltedLoadingMotif.isAutomation(arguments: ["-ApplePersistenceIgnoreState", "YES"], environment: [:]))
        XCTAssertTrue(WiltedLoadingMotif.frozenForAutomation, "this unit-test host renders the pixel baselines")
    }

    func testALabelledIndicatorIsOneSpokenElementAndAnUnlabelledOneIsSilent() async throws {
        await HostedAccessibility.prepare()
        let hosted = HostedView(VStack {
            WiltedLoadingMotif(size: .compact, label: "Verifying download").accessibilityIdentifier("motif-labelled")
            WiltedLoadingMotif(size: .compact).accessibilityIdentifier("motif-decorative")
        })
        let labelled = try XCTUnwrap(hosted.element("motif-labelled"), "the label makes the indicator an element")
        XCTAssertEqual(labelled.label, "Verifying download")
        let frame = labelled.frame.size // VoiceOver rings the drawn larder, which sits inside the 20pt box
        XCTAssertTrue(frame.width > 0 && frame.height > 0 && frame.width <= 20 && frame.height <= 20, "\(frame)")
        XCTAssertNil(hosted.element("motif-decorative"), "adjacent words carry the wait; the art stays silent")
        XCTAssertEqual(hosted.elements().count, 1, "\(hosted.elements().map(\.label))")
    }

    func testSyncingThrottleBannerAndSettingsKeepProgressIdentifiersWithoutSecondSpeech() async throws {
        await HostedAccessibility.prepare()
        let retryingText = "iCloud is rate limiting sync. Retrying now…"
        let retryingHost = HostedView(
            LibrarySyncBannerView(banner: .throttle(text: retryingText, retrying: true), onRecover: {}))
        let retryingBanner = try XCTUnwrap(retryingHost.element("wilted-library-throttle"))
        XCTAssertEqual(retryingBanner.label, retryingText)
        XCTAssertNil(retryingBanner.value, "decorative motif never adds a second value or percentage")
        XCTAssertNil(retryingHost.element("wilted-library-throttle-progress"),
                     "visible decorative motif carries its progress identifier without becoming a spoken element")
        XCTAssertEqual(retryingHost.elements().count, 1, "\(retryingHost.elements().map(\.label))")

        let waitingText = "iCloud is rate limiting sync. Retrying at 9:41 AM."
        let waitingHost = HostedView(
            LibrarySyncBannerView(banner: .throttle(text: waitingText, retrying: false), onRecover: {}))
        XCTAssertEqual(try XCTUnwrap(waitingHost.element("wilted-library-throttle")).label, waitingText)
        XCTAssertEqual(waitingHost.elements().count, 1, "\(waitingHost.elements().map(\.label))")

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let bannerSource = try String(
            contentsOf: root.appendingPathComponent("WiltediOS/Library/LibrarySyncBanner.swift"), encoding: .utf8)
        XCTAssertFalse(bannerSource.contains("ProgressView"))
        XCTAssertFalse(bannerSource.contains("Color.clear"))
        XCTAssertTrue(bannerSource.contains("WiltedLoadingMotif(size: .compact)"))
        XCTAssertEqual(bannerSource.components(separatedBy: "\"wilted-library-throttle-progress\"").count - 1, 1)
        XCTAssertEqual(bannerSource.components(separatedBy: "\"wilted-library-throttle\"").count - 1, 1)

        let settingsSource = try String(
            contentsOf: root.appendingPathComponent("WiltediOS/Library/LibrarySettingsView.swift"), encoding: .utf8)
        XCTAssertFalse(settingsSource.contains("ProgressView"))
        XCTAssertFalse(settingsSource.contains("Color.clear"))
        let devicesStart = try XCTUnwrap(settingsSource.range(of: "private var devicesCard:"))
        let aboutStart = try XCTUnwrap(
            settingsSource.range(of: "private var aboutCard:", range: devicesStart.upperBound..<settingsSource.endIndex))
        let devicesCard = String(settingsSource[devicesStart.lowerBound..<aboutStart.lowerBound])
        XCTAssertTrue(devicesCard.contains("if sync.tone == .active"))
        XCTAssertTrue(devicesCard.contains("WiltedLoadingMotif(size: .compact)"))
        XCTAssertFalse(devicesCard.contains("WiltedLoadingMotif(size: .compact, label:"),
                       "adjacent status text carries the spoken wait in Settings")
        XCTAssertEqual(devicesCard.components(separatedBy: "\"wilted-library-settings-sync-progress\"").count - 1, 1)
        XCTAssertTrue(devicesCard.contains("Text(LibrarySettingsFormat.syncLine(sync, lastRefresh: model.lastSynchronizedAt))"))
        XCTAssertEqual(devicesCard.components(separatedBy: "\"wilted-library-settings-sync-status\"").count - 1, 1)
    }

    func testBothNativeSizesHonorLightDarkSampledMotionAndSettledReducedMotion() throws {
        // Independently transcribed motion samples from the dated approved package.
        // Exact same-renderer PNG equality is stronger than its two-channel limit;
        // this does not compare native pixels with browser contact-strip pixels.
        let times = [0.0, 0.2, 0.4, 0.8, 1.2, 1.55, 1.599, 1.6]
        let reducedMotionTimes: Set<Double> = [0.0, 0.8]
        for size in WiltedLoadingMotifSize.allCases {
            for scheme in [ColorScheme.light, .dark] {
                func image(elapsed: Double, reduced: Bool, retainEvidence: Bool = false) throws -> Data {
                    let renderer = ImageRenderer(content:
                        WiltedLoadingMotifMark(size: size, elapsed: elapsed, reduceMotion: reduced, scheme: scheme)
                            .background(WiltedLoadingMotifGeometry.surface(scheme)))
                    renderer.scale = size == .compact ? 8 : 3
                    let image = try XCTUnwrap(renderer.uiImage)
                    XCTAssertEqual(image.size, CGSize(width: size.rawValue, height: size.rawValue))
                    let pixels = try XCTUnwrap(image.cgImage)
                    XCTAssertEqual(pixels.width, Int(size.rawValue * renderer.scale))
                    XCTAssertEqual(pixels.height, Int(size.rawValue * renderer.scale))
                    if retainEvidence {
                        let attachment = XCTAttachment(image: image)
                        attachment.name = "phone-serpentine-\(Int(size.rawValue))-\(scheme)-\(elapsed)-reduced-\(reduced)"
                        attachment.lifetime = .keepAlways; add(attachment)
                    }
                    return try XCTUnwrap(image.pngData())
                }
                let zero = try image(elapsed: 0, reduced: false, retainEvidence: true)
                for time in times {
                    let moving = try image(elapsed: time, reduced: false, retainEvidence: time == 0.8)
                    if time == 0 || time == 1.6 {
                        XCTAssertEqual(moving, zero)
                    } else {
                        XCTAssertNotEqual(moving, zero, "the dash travels at \(time)")
                    }
                    // Reduced motion ignores elapsed time: the settled frame at the start and in the middle
                    // of the cycle is enough to show it.
                    guard reducedMotionTimes.contains(time) else { continue }
                    XCTAssertEqual(try image(elapsed: time, reduced: true, retainEvidence: time == 0), zero,
                                   "reduced motion is the settled phase-zero dash, not a full outline")
                }
            }
        }
    }
}
