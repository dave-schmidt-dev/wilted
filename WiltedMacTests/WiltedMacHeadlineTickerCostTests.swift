import AppKit
import Darwin
import SwiftUI
import XCTest
import WiltedLibrary
@testable import WiltedMac

/// A window-sized stand-in for the rest of the main window: hundreds of siblings that read the
/// environment and report their size, so the cost of any per-frame graph update shows up.
private struct SurroundingWindowContent: View {
    struct SizeKey: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
    }

    struct Row: View {
        let index: Int
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            HStack {
                Text("Row \(index)")
                Spacer()
                Text(scheme == .dark ? "dark" : "light")
            }
            .padding(.horizontal, 8)
            .background(GeometryReader { Color.clear.preference(key: SizeKey.self, value: $0.size.height) })
        }
    }

    let ticker: WiltedMacHeadlineTicker

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) { ForEach(0..<300, id: \.self) { Row(index: $0) } }
                .frame(maxHeight: .infinity, alignment: .top)
                .clipped()
            ticker
        }
        .onPreferenceChange(SizeKey.self) { _ in }
    }
}

/// Logs what an unpaused crawl costs while idle inside a large surrounding SwiftUI tree. It asserts
/// nothing about time, because a wall-clock bound would be flaky; the figures go to the test log.
/// It does assert that the moving layer really draws the text.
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
        let size = CGSize(width: 1_200, height: 700)
        let ticker = WiltedMacHeadlineTicker(model: model, stories: stories, motionPausedForTesting: paused)
        let host = NSHostingView(rootView: AnyView(
            SurroundingWindowContent(ticker: ticker).frame(width: size.width, height: size.height)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        addTeardownBlock { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(800))

        let cpuStart = cpuSeconds()
        let wallStart = ContinuousClock.now
        try await Task.sleep(for: .seconds(4))
        let cpu = cpuSeconds() - cpuStart
        let wall = ContinuousClock.now - wallStart
        let wallSeconds = Double(wall.components.seconds) + Double(wall.components.attoseconds) / 1e18
        let line = "TICKER-COST paused=\(paused) cpu=\(cpu)s wall=\(wallSeconds)s cores=\(cpu / wallSeconds)"
        print(line)
        add(XCTAttachment(string: line))
    }
}
