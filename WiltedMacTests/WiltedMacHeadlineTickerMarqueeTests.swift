import AppKit
import SwiftUI
import XCTest
import WiltedLibrary
@testable import WiltedMac

@MainActor
final class WiltedMacHeadlineTickerMarqueeTests: XCTestCase {
    private typealias Marquee = WiltedMacHeadlineTickerMarquee

    private func stories(_ count: Int) throws -> [LibraryHeadlineStory] {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        return try (0..<count).map { index in
            try LibraryHeadlineStory(
                id: "marquee-\(index)", title: "Council approves night service number \(index)",
                publisherID: "wire", publisherName: "City Wire", link: URL(string: "https://wire.example.test/\(index)"),
                publishedAt: now, firstSeenAt: now, lastSeenAt: now)
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func track(in host: NSView) -> Marquee.TrackHostView? {
        descendants(of: host).compactMap { $0 as? Marquee.TrackHostView }.first
    }

    private func mount(_ ticker: WiltedMacHeadlineTicker, size: CGSize) -> (NSHostingView<AnyView>, NSWindow) {
        let host = NSHostingView(rootView: AnyView(
            ticker.environment(\.colorScheme, .light).frame(width: size.width, height: size.height)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        return (host, window)
    }

    private func settle(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    func testTimingKeepsTheSteadySpeedAndWrapsSeamlessly() {
        let start = Date(timeIntervalSince1970: 1_000)
        let anchor = WiltedMacHeadlineTickerRunAnchor(offset: 100, since: start)
        let timing = WiltedMacHeadlineTickerMarqueeTiming(
            anchor: anchor, now: start.addingTimeInterval(10), loopWidth: 720)
        XCTAssertEqual(timing.duration, 720 / WiltedMacHeadlineTickerMotion.steadySpeed, accuracy: 1e-9)
        XCTAssertEqual(timing.phase, 100 + 10 * WiltedMacHeadlineTickerMotion.steadySpeed, accuracy: 1e-6)
        XCTAssertEqual(timing.timeOffset, timing.phase / WiltedMacHeadlineTickerMotion.steadySpeed, accuracy: 1e-9)

        let wrapped = WiltedMacHeadlineTickerMarqueeTiming(
            anchor: anchor, now: start.addingTimeInterval(30), loopWidth: 720)
        XCTAssertEqual(wrapped.phase, (100 + 30 * WiltedMacHeadlineTickerMotion.steadySpeed)
            .truncatingRemainder(dividingBy: 720), accuracy: 1e-6)
        XCTAssertLessThan(wrapped.phase, 720)
    }

    func testTheCrawlPathHasNoPerFrameSwiftUIDriver() throws {
        let views = WiltedMacHeadless.sourceRoot().appendingPathComponent("WiltedMac/Views")
        for name in ["WiltedMacHeadlineTicker", "WiltedMacHeadlineTickerMarquee", "WiltedMacHeadlineTickerMotion"] {
            let source = try String(contentsOf: views.appendingPathComponent("\(name).swift"), encoding: .utf8)
                .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            XCTAssertFalse(source.contains("TimelineView"), "\(name) must not tick the window's SwiftUI graph")
            XCTAssertFalse(source.contains("CADisplayLink"), name)
        }
    }

    func testACrawlingTickerIsMovedByOneRepeatingCoreAnimation() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        addTeardownBlock { await model.close() }
        let (host, window) = mount(
            WiltedMacHeadlineTicker(model: model, stories: try stories(20)), size: CGSize(width: 1_200, height: 60))
        addTeardownBlock { window.orderOut(nil) }
        await WiltedMacHeadless.eventually("the crawl animation starts") { track(in: host)?.runningAnimation != nil }

        let layerHost = try XCTUnwrap(track(in: host))
        let animation = try XCTUnwrap(layerHost.runningAnimation, "the crawl must run as a layer animation")
        XCTAssertEqual(animation.keyPath, "transform.translation.x")
        XCTAssertEqual(animation.repeatCount, .infinity)
        XCTAssertEqual(animation.toValue as? CGFloat, -CGFloat(animation.duration) * WiltedMacHeadlineTickerMotion.steadySpeed)
        XCTAssertGreaterThan(animation.duration, 0)
        XCTAssertFalse(layerHost.isHidden)
        XCTAssertNil(layerHost.hitTest(NSPoint(x: 10, y: 10)), "the moving layer never takes a click")
        XCTAssertFalse(layerHost.isAccessibilityElement())
        XCTAssertEqual(descendants(of: layerHost).compactMap { $0 as? NSHostingView<AnyView> }.count, 60,
                       "three copies of twenty stories, drawn once")
    }

    func testAPausedTickerKeepsNoAnimationAndHidesTheMovingLayer() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        addTeardownBlock { await model.close() }
        let (host, window) = mount(
            WiltedMacHeadlineTicker(model: model, stories: try stories(5), motionPausedForTesting: true),
            size: CGSize(width: 900, height: 60))
        addTeardownBlock { window.orderOut(nil) }
        await settle(0.6)

        let layerHost = try XCTUnwrap(track(in: host))
        XCTAssertNil(layerHost.runningAnimation)
        XCTAssertTrue(layerHost.isHidden)
    }

    func testTheMovingLayerDrawsTheSameTextAsTheInteractiveCopies() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        addTeardownBlock { await model.close() }
        let items = try stories(6)
        let size = CGSize(width: 1_200, height: 60)
        let (interactiveHost, interactiveWindow) = mount(
            WiltedMacHeadlineTicker(model: model, stories: items, motionPausedForTesting: true), size: size)
        let (plainHost, plainWindow) = mount(
            WiltedMacHeadlineTicker(
                model: model, stories: items, motionPausedForTesting: true, plainLayerOnlyForTesting: true),
            size: size)
        addTeardownBlock { interactiveWindow.orderOut(nil); plainWindow.orderOut(nil) }
        // Poll until both tickers have drawn something besides their background, then compare.
        var interactive = try WiltedMacHeadless.snapshot(of: interactiveHost)
        var plain = try WiltedMacHeadless.snapshot(of: plainHost)
        await WiltedMacHeadless.eventually("both tickers draw their first frame") {
            interactive = (try? WiltedMacHeadless.snapshot(of: interactiveHost)) ?? interactive
            plain = (try? WiltedMacHeadless.snapshot(of: plainHost)) ?? plain
            return WiltedMacHeadless.distinctColorCount(in: interactive) > 1
                && WiltedMacHeadless.distinctColorCount(in: plain) > 1
        }
        let first = try XCTUnwrap(WiltedMacHeadless.rawRGBA8(of: interactive))
        let second = try XCTUnwrap(WiltedMacHeadless.rawRGBA8(of: plain))
        XCTAssertEqual(first.count, second.count)
        var different = 0
        for index in stride(from: 0, to: first.count, by: 4) where
            (0..<4).contains(where: { abs(Int(first[index + $0]) - Int(second[index + $0])) > 3 }) {
            different += 1
        }
        let fraction = Double(different) / Double(first.count / 4)
        XCTAssertLessThan(fraction, 0.01, "differing pixel fraction \(fraction); snapshot tests allow 1%")
    }
}
