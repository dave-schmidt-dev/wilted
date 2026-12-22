import Foundation
import XCTest
import WiltedDomain
@testable import WiltedMac
@testable import WiltedProducer

/// Drives the shipped `scripts/wilted-ctl` against a real socket server and a temporary library.
@MainActor
final class WiltedMacControlEndToEndTests: XCTestCase {
    private static let oldURL = URL(string: "https://feeds.example.test/news.xml")!
    private static let newURL = URL(string: "https://feeds.example.test/news-v2.xml")!

    func testClientListsRefusesWithoutConfirmReplacesAndReportsTheAppStopped() async throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("ctl-end-to-end"),
            podcastFeedClient: PodcastFeedClient(loader: TwoFeedLoader()),
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let commands = WiltedMacControlCommands(model: model)
        let followed = await commands.execute(.follow(url: Self.oldURL, headlinesOnly: true))
        XCTAssertTrue(followed.ok, followed.message)

        // sun_path holds 104 bytes, so the socket cannot sit in the nested test temp root.
        let base = FileManager.default.temporaryDirectory.path.utf8.count < 60
            ? FileManager.default.temporaryDirectory : URL(fileURLWithPath: Self.userTemporaryDirectory())
        let root = base.appendingPathComponent("wc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let server = WiltedMacControlServer(controlDirectory: root.appendingPathComponent("control")) { request in
            await commands.execute(request)
        }
        try server.start()
        addTeardownBlock { server.stop() }
        let socket = server.socketURL.path

        let listed = try await run(["--json", "list"], socket: socket)
        XCTAssertEqual(listed.status, 0, listed.errors)
        let response = try JSONDecoder().decode(WiltedMacControlResponse.self, from: Data(listed.output.utf8))
        XCTAssertEqual(response.feeds?.map(\.url), [Self.oldURL.absoluteString])
        XCTAssertEqual(response.feeds?.first?.headlinesOnly, true)

        let replace = ["replace", Self.oldURL.absoluteString, Self.newURL.absoluteString]
        let refused = try await run(replace, socket: socket)
        XCTAssertEqual(refused.status, 1)
        XCTAssertTrue(refused.errors.contains("--yes"), refused.errors)
        XCTAssertEqual(model.subscriptions.map(\.feedURL), [Self.oldURL])

        let replaced = try await run(replace + ["--yes"], socket: socket)
        XCTAssertEqual(replaced.status, 0, replaced.errors)
        XCTAssertEqual(model.subscriptions.map(\.feedURL), [Self.newURL])
        let store = try XCTUnwrap(model.store)
        let headlinesOnly = try await store.isNews(feedID: ItemID.articleFeed(canonicalFeedURL: Self.newURL))
        XCTAssertTrue(headlinesOnly)

        server.stop()
        let stopped = try await run(["list"], socket: socket)
        XCTAssertEqual(stopped.status, 3, stopped.errors)
    }

    private struct ClientRun: Sendable {
        let status: Int32
        let output: String
        let errors: String
    }

    /// Runs the client off the main actor, which the app's side of each command needs.
    private func run(_ arguments: [String], socket: String) async throws -> ClientRun {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/wilted-ctl").path
        return try await Task.detached {
            let process = Process()
            let output = Pipe(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script, "--socket", socket] + arguments
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            // Every answer here is far below a pipe's buffer, so waiting first cannot block the client.
            process.waitUntilExit()
            return ClientRun(
                status: process.terminationStatus,
                output: String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                errors: String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }.value
    }

    private static func userTemporaryDirectory() -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        return String(decoding: buffer.prefix(max(0, length - 1)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private struct TwoFeedLoader: PodcastFeedLoading {
        func load(_ url: URL, maximumBytes: Int) async throws -> PodcastFeedHTTPResponse {
            let body = "<rss version=\"2.0\"><channel><title>Daily Wire</title><item><guid>p</guid>"
                + "<title>Post</title><link>https://feeds.example.test/p</link></item></channel></rss>"
            return PodcastFeedHTTPResponse(url: url, statusCode: 200, data: Data(body.utf8))
        }
    }
}
