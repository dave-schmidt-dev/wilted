import AVFoundation
import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

final class TestMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private let origin = ContinuousClock().now
    private var elapsed: Duration = .zero

    var now: ContinuousClock.Instant { lock.withLock { origin.advanced(by: elapsed) } }
    var elapsedSeconds: TimeInterval {
        lock.withLock {
            let parts = elapsed.components
            return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        }
    }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { elapsed += .milliseconds(Int64((seconds * 1_000).rounded())) }
    }
}

private final class DecoderJournalCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var lines: [String] { lock.withLock { stored } }

    func append(_ line: String) {
        lock.withLock { stored.append(line) }
    }
}

@MainActor
func makeSilentWAV(in directory: URL, named name: String = "tone.wav", seconds: TimeInterval = 2) throws -> URL {
    let file = directory.appendingPathComponent(name)
    let sampleRate = 8_000.0
    let frameCount = AVAudioFrameCount(sampleRate * seconds)
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
    buffer.frameLength = frameCount
    buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(frameCount))
    let writer = try AVAudioFile(forWriting: file, settings: format.settings)
    try writer.write(from: buffer)
    return file
}

@MainActor
func drainMainActor() async {
    await Task { @MainActor in }.value
}

@MainActor
extension LibraryAudioEngineRunTests {
    var entryID: ItemID { try! ItemID(rawValue: "audio-run-test") }

    func item(_ file: URL) -> LibraryPlayer.Item {
        LibraryPlayer.Item(entryID: entryID, title: "Test", showTitle: "Test show", fileURL: file)
    }

    func makeRig(
        decoderFactory: @escaping (URL) throws -> AVAudioPlayer = { try AVAudioPlayer(contentsOf: $0) },
        seconds: TimeInterval = 2,
        clock: TestMonotonicClock? = nil,
        events: any LibrarySessionEvents = RuntimeFakeEvents(),
        engineStopGrace: Duration = LibraryPlayer.defaultEngineStopGrace,
        fileName: String = "tone.wav"
    ) throws -> (LibraryPlayer, LibraryAudioEngine, URL) {
        let file = try makeSilentWAV(in: scratch, named: fileName, seconds: seconds)
        let engine: LibraryAudioEngine = if let clock {
            LibraryAudioEngine(decoderFactory: decoderFactory, monotonicNow: { clock.now })
        } else {
            LibraryAudioEngine(decoderFactory: decoderFactory)
        }
        let player = LibraryPlayer(
            engine: engine,
            session: RuntimeFakeSession(),
            nowPlaying: RuntimeFakeNowPlaying(),
            remoteCommands: RuntimeFakeRemote(),
            sessionEvents: events,
            tickInterval: .seconds(3_600),
            engineStopGrace: engineStopGrace
        )
        return (player, engine, file)
    }

    func testLiveAdapterRecordsSanitizedDecoderFinishDiagnosticsWithoutRawMetadataOrCrossItemAttribution() async throws {
        let clock = TestMonotonicClock()
        let publicCapture = DecoderJournalCapture()
        let journalURL = scratch.appendingPathComponent("playback-journal.log")
        let journalClock = TestMonotonicClock()
        let journal = LibraryJournal(
            url: journalURL,
            now: { Date(timeIntervalSince1970: 1_700_000_000 + journalClock.elapsedSeconds) },
            logLine: { publicCapture.append($0) })

        let secretFile = try makeSilentWAV(in: scratch, named: "Secret-Episode-File.wav", seconds: 100)
        let engine = LibraryAudioEngine(monotonicNow: { clock.now })
        let player = LibraryPlayer(
            engine: engine,
            session: RuntimeFakeSession(),
            nowPlaying: RuntimeFakeNowPlaying(),
            remoteCommands: RuntimeFakeRemote(),
            sessionEvents: PlayerFakeEvents(),
            tickInterval: .seconds(3_600))
        player.journal = journal

        let firstID = try ItemID(rawValue: "private-ep-991a")
        let secondID = try ItemID(rawValue: "other-ep-442b")
        let firstItem = LibraryPlayer.Item(
            entryID: firstID, title: "Confidential Episode Title",
            showTitle: "Private Feed Name", fileURL: secretFile)
        let secondItem = LibraryPlayer.Item(
            entryID: secondID, title: "Unrelated Replacement Title",
            showTitle: "Other Private Feed", fileURL: secretFile)

        XCTAssertTrue(player.start(firstItem, at: 23))
        let countAfterStart = publicCapture.lines.count
        player.refreshPosition()
        XCTAssertEqual(publicCapture.lines.count, countAfterStart, "ticks must never write journal lines")

        // 1. Premature callback despite wall-clock jump and zeroed decoder cursor.
        journalClock.advance(7_200)
        let decoder1 = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(1.0)
        decoder1.stop()
        decoder1.currentTime = 0
        let prematurePos = String(format: "%.1f", engine.lastCredibleTime)
        XCTAssertEqual(engine.lastCredibleTime, 23, accuracy: 0.25)
        try XCTUnwrap(decoder1.delegate).audioPlayerDidFinishPlaying?(decoder1, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .paused)

        // 2. Explicit decoder failure (successfully: false).
        XCTAssertTrue(player.play())
        let decoder2 = try XCTUnwrap(engine.decoderForTesting)
        decoder2.stop()
        decoder2.currentTime = 0
        let failedPos = String(format: "%.1f", engine.lastCredibleTime)
        XCTAssertEqual(engine.lastCredibleTime, 23, accuracy: 0.25)
        try XCTUnwrap(decoder2.delegate).audioPlayerDidFinishPlaying?(decoder2, successfully: false)
        await drainMainActor()
        XCTAssertEqual(player.status, .paused)

        // 3. Accepted natural completion records pre-end credible position before natural-end sets 100.0.
        XCTAssertTrue(player.play())
        let decoder3 = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(77.0)
        decoder3.stop()
        decoder3.currentTime = 0
        let acceptedPos = String(format: "%.1f", engine.lastCredibleTime)
        XCTAssertEqual(engine.lastCredibleTime, 23, accuracy: 0.25)
        try XCTUnwrap(decoder3.delegate).audioPlayerDidFinishPlaying?(decoder3, successfully: true)
        await waitUntil { player.status == .ended }

        // 4. Stale callback from firstItem after secondItem is loaded must not attribute to secondItem.
        XCTAssertTrue(player.start(secondItem, at: 12))
        try XCTUnwrap(decoder3.delegate).audioPlayerDidFinishPlaying?(decoder3, successfully: true)
        await drainMainActor()

        let fileLines = try String(contentsOf: journalURL, encoding: .utf8)
            .components(separatedBy: .newlines).filter { !$0.isEmpty }
        let fileBodies = fileLines.map { line -> String in
            guard let space = line.firstIndex(of: " ") else { return line }
            return String(line[line.index(after: space)...])
        }
        XCTAssertEqual(publicCapture.lines, fileBodies.map { PlaybackJournalPrivacy.publicLogLine(from: $0) })

        let expectedPremature = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "decoder-finish method=audioPlayerDidFinishPlaying result=premature entry=\(firstID.rawValue) position=\(prematurePos) duration=100.0")
        let expectedFailed = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "decoder-finish method=audioPlayerDidFinishPlaying result=failed entry=\(firstID.rawValue) position=\(failedPos) duration=100.0")
        let expectedAccepted = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "decoder-finish method=audioPlayerDidFinishPlaying result=accepted entry=\(firstID.rawValue) position=\(acceptedPos) duration=100.0")
        let expectedNaturalEnd = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "stop reason=natural-end entry=\(firstID.rawValue) position=100.0")
        let expectedStale = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "decoder-finish method=audioPlayerDidFinishPlaying result=stale entry=\(firstID.rawValue) position=\(acceptedPos) duration=100.0")

        let acceptedIndex = try XCTUnwrap(fileBodies.firstIndex(of: expectedAccepted))
        let naturalEndIndex = try XCTUnwrap(fileBodies.firstIndex(of: expectedNaturalEnd))
        XCTAssertLessThan(acceptedIndex, naturalEndIndex, "decoder-finish precedes forced end position overwrite")
        XCTAssertTrue(fileBodies.contains(expectedPremature))
        XCTAssertTrue(fileBodies.contains(expectedFailed))
        let staleIndex = try XCTUnwrap(fileBodies.lastIndex(of: expectedStale))
        XCTAssertFalse(
            fileBodies[staleIndex].contains(PlaybackJournalRecord.itemTag(secondID)),
            "stale callback from first item must never be attributed to the replacement item")

        XCTAssertTrue(expectedPremature.contains("method=audioPlayerDidFinishPlaying"))
        XCTAssertTrue(expectedPremature.contains("result=premature"))
        XCTAssertTrue(expectedFailed.contains("result=failed"))
        XCTAssertTrue(expectedAccepted.contains("result=accepted"))
        XCTAssertTrue(expectedStale.contains("result=stale"))
        XCTAssertTrue(publicCapture.lines.contains("schema=2 source=phone event=decoder-finish result=premature"))
        XCTAssertTrue(publicCapture.lines.contains("schema=2 source=phone event=decoder-finish result=accepted"))

        let publicOutput = publicCapture.lines.joined(separator: "\n")
        XCTAssertFalse(publicOutput.contains(PlaybackJournalRecord.itemTag(firstID)))
        XCTAssertFalse(publicOutput.contains(PlaybackJournalRecord.itemTag(secondID)))
        XCTAssertFalse(publicOutput.contains("position="))
        XCTAssertFalse(publicOutput.contains("duration="))

        let combinedOutput = fileLines.joined(separator: "\n") + "\n" + publicOutput
        for forbidden in [
            firstID.rawValue, secondID.rawValue,
            "Confidential Episode Title", "Private Feed Name",
            "Unrelated Replacement Title", "Other Private Feed",
            "Secret-Episode-File.wav", secretFile.path
        ] {
            XCTAssertFalse(combinedOutput.contains(forbidden), "output leaked raw metadata: \(forbidden)")
        }
    }
}
