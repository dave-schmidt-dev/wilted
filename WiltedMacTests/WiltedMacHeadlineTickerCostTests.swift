import AppKit
import Darwin
import SwiftUI
import XCTest
import WiltedLibrary
@testable import WiltedMac

/// Logs what an unpaused crawl costs while idle (about 0.5 of a core before the plain-text layer, about
/// 0.16 after, against 0.05 paused). It asserts nothing about time, because a wall-clock bound would be
/// flaky; the numbers go to the test log. It does assert that the moving layer really draws the text.
@MainActor
final class WiltedMacHeadlineTickerCostTests: XCTestCase {
    private func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    func testLogIdleCrawlCpuCost() async throws { try await measure(paused: false) }

    func testLogPausedControlCpuCost() async throws { try await measure(paused: true) }

    private func measure(paused: Bool) async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        addTeardownBlock { await model.close() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stories = try (0..<20).map { index in
            try LibraryHeadlineStory(
                id: "cost-\(index)", title: "Council approves night service number \(index) for the east side",
                publisherID: "wire", publisherName: "City Wire", link: URL(string: "https://wire.example.test/\(index)"),
                publishedAt: now, firstSeenAt: now, lastSeenAt: now)
        }
        let size = CGSize(width: 1_200, height: 60)
        let host = NSHostingView(rootView: AnyView(
            WiltedMacHeadlineTicker(model: model, stories: stories, motionPausedForTesting: paused).frame(width: size.width, height: size.height)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        addTeardownBlock { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(500))

        let cpuStart = cpuSeconds()
        let wallStart = ContinuousClock.now
        try await Task.sleep(for: .seconds(4))
        let cpu = cpuSeconds() - cpuStart
        let wall = (ContinuousClock.now - wallStart)
        let wallSeconds = Double(wall.components.seconds) + Double(wall.components.attoseconds) / 1e18
        if !paused {
            let text = try WiltedMacHeadless.recognizedText(in: host).joined(separator: " ")
            XCTAssertTrue(text.contains("Council approves night service"), text)
        }
        let line = ("TICKER-COST paused=\(paused) visible=\(window.isVisible) occlusion=\(window.occlusionState.contains(.visible)) cpu=\(cpu)s wall=\(wallSeconds)s cores=\(cpu / wallSeconds)")
        print(line)
        add(XCTAttachment(string: line))
    }
}
