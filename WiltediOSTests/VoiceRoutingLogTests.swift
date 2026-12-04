import Foundation
@preconcurrency import Intents
import SwiftUI
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class VoiceRoutingLogTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() async throws {
        tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("voice-routing-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
    }

    // MARK: - Retention and Capping

    func testKeptListCapsAt50LinesAndPreservesNewestLine() {
        let fileURL = tempDirectory.appendingPathComponent("test-cap.log")
        let log = VoiceRoutingLog(fileURL: fileURL)

        // Exactly full: nothing is evicted yet.
        for i in 1...50 {
            log.log("line-\(i)")
        }
        XCTAssertEqual(log.lines().count, 50, "exactly full: the kept list holds 50 lines")
        XCTAssertEqual(log.lines().first, "line-1", "exactly full: nothing is evicted yet")
        XCTAssertEqual(log.lines().last, "line-50", "exactly full: the newest line is last")

        // One past full: the oldest line goes, the newest is never lost.
        log.log("line-51")
        XCTAssertEqual(log.lines().count, 50, "one past full: the list stays at 50")
        XCTAssertEqual(log.lines().last, "line-51", "one past full: newest line must never be lost when list is full")
        XCTAssertEqual(log.lines().first, "line-2", "one past full: oldest line must be evicted")

        for i in 52...70 {
            log.log("line-\(i)")
        }

        let lines = log.lines()
        XCTAssertEqual(lines.count, 50, "the kept list must not grow past 50 lines")
        XCTAssertEqual(lines.first, "line-21", "the oldest 20 lines must be dropped")
        XCTAssertEqual(lines.last, "line-70", "the newest line must be preserved")

        // Also verify reloading from disk retains the exact capped list
        let reloaded = VoiceRoutingLog(fileURL: fileURL)
        XCTAssertEqual(reloaded.lines().count, 50)
        XCTAssertEqual(reloaded.lines().first, "line-21")
        XCTAssertEqual(reloaded.lines().last, "line-70")
    }

    // MARK: - Line Formatting

    func testAppIntentLineFormatting() {
        let line = VoiceRoutingLog.appIntentLine(
            path: "PlayNextEpisodeIntent.perform",
            command: "playNext(show: nil)",
            outcome: "Playing episode 1.")
        XCTAssertEqual(
            line,
            "PlayNextEpisodeIntent.perform: command=playNext(show: nil), outcome=Playing episode 1.")
    }

    func testSiriKitLineFormattingWithAndWithoutSearchFields() {
        let search = INMediaSearch(
            mediaType: .podcastShow,
            sortOrder: .newest,
            mediaName: "Planet Money",
            artistName: "NPR",
            albumName: "Show Album",
            genreNames: nil,
            moodNames: nil,
            releaseDate: nil,
            reference: .unknown,
            mediaIdentifier: nil)

        // Same call and per-field checks, with the search present and absent.
        let cases: [(label: String, path: String, outcome: String, search: INMediaSearch?, prechosen: Bool, fields: [String])] = [
            ("search fields present", "PlayMediaIntentHandler.resolveMediaItems", "unsupported", search, false,
             ["mediaType=podcastShow", "mediaName=Planet Money", "artistName=NPR", "albumName=Show Album",
              "sortOrder=newest", "prechosen=false"]),
            ("search fields nil", "PlayMediaIntentHandler.handle", "failure", nil, true,
             ["mediaType=none", "mediaName=none", "artistName=none", "albumName=none",
              "sortOrder=none", "prechosen=true"]),
        ]
        for testCase in cases {
            let line = VoiceRoutingLog.siriKitLine(
                path: testCase.path,
                outcome: testCase.outcome,
                search: testCase.search,
                prechosen: testCase.prechosen)

            XCTAssertTrue(line.hasPrefix("\(testCase.path):"), "\(testCase.label): \(line)")
            XCTAssertTrue(line.contains("outcome=\(testCase.outcome)"), "\(testCase.label): \(line)")
            for field in testCase.fields {
                XCTAssertTrue(line.contains(field), "\(testCase.label): missing \(field) in \(line)")
            }
        }
    }

    func testExtensionLineFormattingMatchesFormat() {
        let search = INMediaSearch(
            mediaType: .podcastEpisode,
            sortOrder: .unknown,
            mediaName: "Episode Title",
            artistName: "Artist",
            albumName: nil,
            genreNames: nil,
            moodNames: nil,
            releaseDate: nil,
            reference: .unknown,
            mediaIdentifier: nil)

        let line = PlayMediaExtensionHandler.siriKitLine(
            path: "PlayMediaExtensionHandler.resolveMediaItems",
            outcome: "notRequired",
            search: search,
            prechosen: false)

        XCTAssertTrue(line.hasPrefix("PlayMediaExtensionHandler.resolveMediaItems:"))
        XCTAssertTrue(line.contains("outcome=notRequired"))
        XCTAssertTrue(line.contains("mediaType=podcastEpisode"))
        XCTAssertTrue(line.contains("mediaName=Episode Title"))
        XCTAssertTrue(line.contains("artistName=Artist"))
        XCTAssertTrue(line.contains("albumName=none"))
        XCTAssertTrue(line.contains("sortOrder=unknown"))
        XCTAssertTrue(line.contains("prechosen=false"))
    }

    // MARK: - Settings View Model Integration

    func testSupportRowsIncludeTheVoiceRoutingLogWithCopy() {
        let lines = ["Line 1: playNext", "Line 2: outcome=success"]
        let rows = LibrarySettingsFormat.supportRows(deviceID: "phone-test-id", voiceLines: lines, requests: nil)
        XCTAssertEqual(rows.map(\.identifier),
                       [LibrarySettingsFormat.deviceIdentifier, LibrarySettingsFormat.voiceRoutingLogIdentifier])
        let voiceRow = rows.first { $0.identifier == LibrarySettingsFormat.voiceRoutingLogIdentifier }
        XCTAssertEqual(voiceRow?.value, "Line 1: playNext\nLine 2: outcome=success")
        XCTAssertTrue(voiceRow?.isCopyable == true, "Voice routing log row must have a copy button")
        XCTAssertTrue(voiceRow?.wrapsText == true)
    }

    func testSupportRowsWithEmptyVoiceLinesShowNone() {
        let rows = LibrarySettingsFormat.supportRows(deviceID: "phone-1", voiceLines: [], requests: nil)
        let voiceRow = rows.first { $0.identifier == LibrarySettingsFormat.voiceRoutingLogIdentifier }
        XCTAssertEqual(voiceRow?.value, "None")
        XCTAssertTrue(voiceRow?.isCopyable == true)
    }
}
