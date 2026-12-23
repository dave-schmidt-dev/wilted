import Foundation
import XCTest
@testable import WiltedMac

/// The failure table against the codes the checkout's Python can raise.
final class WiltedCloudPrepareFailureTableTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func sources() throws -> [URL] {
        let named = [
            "enclosure_fetch", "public_fetch", "ffmpeg", "prepare_job", "prepare_render", "audio",
            "transcribe_job", "speech", "runtime", "gemini",
        ].map { root.appendingPathComponent("Server/\($0).py") }
        let worker = root.appendingPathComponent("Producer/Workers/wilted_worker", isDirectory: true)
        let modules = try FileManager.default.contentsOfDirectory(at: worker, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "py" }
        return named + modules + [root.appendingPathComponent("Producer/Workers/wilted_pipeline.py")]
    }

    /// Every way those files spell a failure code.
    private let patterns = [
        #"(?:Rejected|WorkerError|_fail)\(\s*"([a-z][a-z0-9_-]+)""#,
        #""code":\s*"([a-z][a-z0-9_-]+)""#,
        #"\bfailure\("cloud-[a-z]+",\s*"([a-z][a-z0-9_-]+)""#,
        #"\bcode(?:, message)? = "([a-z][a-z0-9_-]+)""#,
        #""(run-[a-z]+)""#,
        #"else "(cloud-[a-z-]+)""#,
        #"failure="([a-z0-9_-]+)""#,
        #"fallback(?:: str)? ?= ?"([a-z][a-z_-]+)""#,
    ]

    func testEveryFailureCodeInTheSourcesHasAnExplicitAnswer() throws {
        var found: [String: String] = [:]
        for file in try sources() {
            let text = try String(contentsOf: file, encoding: .utf8)
            for pattern in patterns {
                let expression = try NSRegularExpression(pattern: pattern)
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                for match in expression.matches(in: text, range: range) {
                    if let code = Range(match.range(at: 1), in: text) {
                        found[String(text[code])] = file.lastPathComponent
                    }
                }
            }
        }
        // The scan must keep seeing each family, or the check proves nothing.
        for known in [
            "dns_failed", "ffmpeg_decode_failed", "longer-than-stated", "pinned_model_missing", "run-died",
            "cloud-too-long", "discard-unfinished", "cut-render-failed", "speech-episode-fault",
        ] {
            XCTAssertNotNil(found[known], "the scan no longer finds \(known)")
        }
        XCTAssertGreaterThan(found.count, 140)
        for (code, file) in found where !WiltedCloudPrepareFailure.allCodes.contains(code) {
            XCTFail("\(file) code \(code) needs an explicit answer")
        }
    }

    func testEachCodeHasOneAnswer() {
        let groups = [
            WiltedCloudPrepareFailure.restartCodes, WiltedCloudPrepareFailure.thisMacCodes,
            WiltedCloudPrepareFailure.uploadPathCodes, WiltedCloudPrepareFailure.failedCodes,
        ]
        XCTAssertEqual(groups.reduce(0) { $0 + $1.count }, WiltedCloudPrepareFailure.allCodes.count)
        for code in ["dns_failed", "private_address", "ffmpeg_decode_failed", "duration_unreadable"] {
            XCTAssertEqual(WiltedCloudPrepareFailure.answer(for: code), .uploadPath, code)
        }
        for code in ["longer-than-stated", "run-died", "run-timeout", "gone"] {
            XCTAssertEqual(WiltedCloudPrepareFailure.answer(for: code), .restartOnce, code)
        }
        XCTAssertEqual(WiltedCloudPrepareFailure.answer(for: "cloud-too-long"), .thisMac)
        for code in ["ai-unavailable", "ffmpeg_encode_failed", "output_too_large", "something-new"] {
            XCTAssertEqual(WiltedCloudPrepareFailure.answer(for: code), .failed, code)
        }
    }
}
