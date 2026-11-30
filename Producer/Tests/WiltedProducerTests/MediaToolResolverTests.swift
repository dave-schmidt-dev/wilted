import Foundation
import XCTest
@testable import WiltedProducer

/// The bundled Helpers copy outranks developer installs, and the
/// `WILTED_PIPELINE_TOOL_PATH` override stays authoritative.
final class MediaToolResolverTests: XCTestCase {
    private lazy var directory = OwnedTestTemp.root
        .appendingPathComponent("wilted-media-tools-\(UUID().uuidString)", isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A directory holding an executable stub named `tool`, mode 0755.
    private func makeToolDirectory(tool: String) throws -> URL {
        let tools = directory.appendingPathComponent("\(tool)-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try makeExecutableStub(named: tool, in: tools)
        return tools
    }

    /// A fake `.app` whose `Contents/Helpers` holds an executable `tool`.
    private func makeBundle(tool: String) throws -> URL {
        let bundle = directory.appendingPathComponent("Wilted-\(UUID().uuidString).app", isDirectory: true)
        let helpers = bundle.appendingPathComponent("Contents/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try makeExecutableStub(named: tool, in: helpers)
        return bundle
    }

    private func makeExecutableStub(named name: String, in directory: URL) throws {
        let stub = directory.appendingPathComponent(name)
        try "#!/bin/sh\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
    }

    private func helpersPath(_ bundle: URL) -> String { bundle.appendingPathComponent("Contents/Helpers").path }

    func testBundledHelpersWinWhenHomebrewAlsoHoldsFFmpeg() throws {
        let bundle = try makeBundle(tool: "ffmpeg")
        let inherited = try makeToolDirectory(tool: "ffmpeg")
        let resolver = MediaToolResolver(bundleURL: bundle, environment: ["PATH": inherited.path])

        XCTAssertEqual(resolver.bundledToolDirectory?.path, helpersPath(bundle))
        XCTAssertEqual(resolver.toolDirectories(inheritedPATH: inherited.path),
                       [helpersPath(bundle), inherited.path] + MediaToolResolver.homebrewToolDirectories)
        XCTAssertEqual(resolver.resolve(tool: "ffmpeg")?.path, helpersPath(bundle) + "/ffmpeg")
    }

    func testOverrideSuppressesTheBundledCopyAndKeepsInheritedPATHFirst() throws {
        let bundle = try makeBundle(tool: "ffmpeg")
        let override = try makeToolDirectory(tool: "ffmpeg")
        let resolver = MediaToolResolver(
            bundleURL: bundle, environment: ["WILTED_PIPELINE_TOOL_PATH": override.path, "PATH": "/usr/bin"]
        )

        XCTAssertNil(resolver.bundledToolDirectory)
        XCTAssertEqual(resolver.toolDirectories(inheritedPATH: "/usr/bin"), ["/usr/bin", override.path])
        XCTAssertEqual(resolver.resolve(tool: "ffmpeg")?.path, override.appendingPathComponent("ffmpeg").path)
    }

    func testHelpersWithoutTheToolFallBackToLaterDirectories() throws {
        let bundle = try makeBundle(tool: "ffprobe")
        let inherited = try makeToolDirectory(tool: "ffmpeg")
        let resolver = MediaToolResolver(bundleURL: bundle, environment: ["PATH": inherited.path])

        XCTAssertEqual(resolver.resolve(tool: "ffmpeg")?.path, inherited.appendingPathComponent("ffmpeg").path)
        XCTAssertEqual(resolver.resolve(tool: "ffprobe")?.path, helpersPath(bundle) + "/ffprobe")
        XCTAssertNil(resolver.resolve(tool: "ffdump"))
    }

    func testInheritedPATHKeepsItsOrderAndRepeats() {
        // The pre-push hook's PATH repeats entries; the worker must still see it verbatim.
        XCTAssertEqual(
            MediaToolResolver.order(preferred: ["/H", "/H"], inherited: "/a:/b:/a:/H:/b", trailing: ["/b", "/t", "/t"]),
            ["/H", "/a", "/b", "/a", "/b", "/t"])
    }

    func testMissingHelpersLeavesTodaysOrderUnchanged() throws {
        let bundle = directory.appendingPathComponent("NoHelpers.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let resolver = MediaToolResolver(bundleURL: bundle, environment: [:])

        XCTAssertNil(resolver.bundledToolDirectory)
        XCTAssertEqual(resolver.toolDirectories(inheritedPATH: "/usr/bin:/bin:/opt/homebrew/bin"),
                       ["/usr/bin", "/bin", "/opt/homebrew/bin", "/usr/local/bin"])
        XCTAssertNil(MediaToolResolver(bundleURL: nil, environment: [:]).bundledToolDirectory)
    }

    func testEmptyOverrideSearchesOnlyTheInheritedPATH() throws {
        let bundle = try makeBundle(tool: "ffmpeg")
        let resolver = MediaToolResolver(bundleURL: bundle, environment: ["WILTED_PIPELINE_TOOL_PATH": ""])

        XCTAssertNil(resolver.bundledToolDirectory)
        XCTAssertEqual(resolver.toolDirectories(inheritedPATH: "/usr/bin"), ["/usr/bin"])
    }

    func testNonExecutableStubIsSkipped() throws {
        let bundle = try makeBundle(tool: "ffmpeg")
        try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                              ofItemAtPath: helpersPath(bundle) + "/ffmpeg")
        let inherited = try makeToolDirectory(tool: "ffmpeg")
        let resolver = MediaToolResolver(bundleURL: bundle, environment: ["PATH": inherited.path])

        XCTAssertEqual(resolver.resolve(tool: "ffmpeg")?.path, inherited.appendingPathComponent("ffmpeg").path)
    }

    // MARK: Consumers

    func testWorkerPATHPutsHelpersFirstOnceEvenWhenInheritedAlreadyHoldsIt() throws {
        let bundle = try makeBundle(tool: "ffmpeg")
        let helpers = helpersPath(bundle)
        let configuration = SubprocessPodcastPipelineRunner.Configuration.resolved(environment: [:], bundleURL: bundle)

        XCTAssertEqual(configuration.workerPATH(inherited: "/usr/bin:/bin"),
                       "\(helpers):/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin")
        XCTAssertEqual(configuration.workerPATH(inherited: "/usr/bin:\(helpers):/bin"),
                       "\(helpers):/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin")
    }

    func testWorkerPATHWithoutHelpersIsTodaysPATH() throws {
        let bundle = directory.appendingPathComponent("NoHelpers.app", isDirectory: true)
        let configuration = SubprocessPodcastPipelineRunner.Configuration.resolved(environment: [:], bundleURL: bundle)

        XCTAssertEqual(configuration.workerPATH(inherited: "/usr/bin:/bin"),
                       "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin")
    }

    func testWorkerPATHWithOverrideIgnoresBundledHelpers() throws {
        let bundle = try makeBundle(tool: "ffmpeg")
        let configuration = SubprocessPodcastPipelineRunner.Configuration.resolved(
            environment: ["WILTED_PIPELINE_TOOL_PATH": "/opt/tools"], bundleURL: bundle)

        XCTAssertEqual(configuration.workerPATH(inherited: "/usr/bin"), "/usr/bin:/opt/tools")
    }

    func testNarrationEncoderPrefersHelpersThenFallsBackToAPlaceholder() throws {
        let bundle = try makeBundle(tool: "ffmpeg")
        let home = directory.appendingPathComponent("home", isDirectory: true)

        let bundled = ArticleNarrationConfiguration.resolved(home: home, environment: [:], bundleURL: bundle)
        XCTAssertEqual(bundled.encoderURL.path, helpersPath(bundle) + "/ffmpeg")

        let overridden = ArticleNarrationConfiguration.resolved(
            home: home, environment: ["WILTED_PIPELINE_TOOL_PATH": directory.path, "PATH": ""], bundleURL: bundle)
        XCTAssertEqual(overridden.encoderURL, ArticleNarrationConfiguration.missingEncoderURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: overridden.encoderURL.path))
    }
}
