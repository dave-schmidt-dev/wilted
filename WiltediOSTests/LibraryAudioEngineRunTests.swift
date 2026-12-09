import AVFoundation
import Foundation
import WiltedDomain
import XCTest
@testable import WiltediOS

private final class DecoderFactoryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCalls = 0

    var calls: Int { lock.withLock { storedCalls } }

    func make(_ url: URL) throws -> AVAudioPlayer {
        lock.withLock { storedCalls += 1 }
        return try AVAudioPlayer(contentsOf: url)
    }
}

@MainActor
final class LibraryAudioEngineRunTests: XCTestCase {
    private var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("audio-run-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testFirstTaggedRunReplacesDecoderUsedForUntaggedPlayback() throws {
        let factory = DecoderFactoryCounter()
        let (_, engine, file) = try makeRig(decoderFactory: factory.make)
        try engine.load(url: file, completionGeneration: 7)
        let oldDecoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertTrue(engine.play())
        engine.pause()

        XCTAssertTrue(engine.setPlaybackRunID(1))
        XCTAssertEqual(factory.calls, 2)
        XCTAssertFalse(engine.decoderForTesting === oldDecoder)
    }

    func testFirstArmReusesLoadedDecoderAndStaleOldDecoderCannotFinishNewRun() async throws {
        let factory = DecoderFactoryCounter()
        let (player, engine, file) = try makeRig(decoderFactory: factory.make)
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 0))
        XCTAssertEqual(factory.calls, 1, "the loaded, prepared decoder is reused for its first run")
        let oldDecoder = try XCTUnwrap(engine.decoderForTesting)

        player.pause()
        player.seek(to: 0.5)
        XCTAssertTrue(player.play())
        XCTAssertEqual(factory.calls, 2, "a later run gets a decoder with fresh callback identity")
        let newDecoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertFalse(oldDecoder === newDecoder, "A new playback run needs its own decoder identity")

        try XCTUnwrap(oldDecoder.delegate).audioPlayerDidFinishPlaying?(oldDecoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .playing)
        XCTAssertEqual(player.position, 0.5, accuracy: 0.05)
        XCTAssertEqual(finishes, 0)

        try XCTUnwrap(newDecoder.delegate).audioPlayerDidFinishPlaying?(newDecoder, successfully: true)
        await waitUntil { player.status == .ended }
        XCTAssertEqual(finishes, 1)
    }

    func testNaturalEOFDuringSpeechHoldCompletesAfterTheHeadline() async throws {
        let (player, engine, file) = try makeRig()
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 0))
        let decoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertTrue(player.holdForSpeech(title: "Headline"))

        try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .playing)
        XCTAssertNotNil(player.speechHold)
        XCTAssertEqual(finishes, 0)

        player.releaseSpeechHold(resume: true)
        XCTAssertEqual(player.status, .ended)
        XCTAssertEqual(finishes, 1)
        XCTAssertFalse(engine.isPlaying)
    }

    func testEOFQueuedByDecoderBeforeSpeechReleaseIsNotLost() async throws {
        let (player, engine, file) = try makeRig()
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 0))
        let decoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertTrue(player.holdForSpeech(title: "Headline"))

        try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
        player.releaseSpeechHold(resume: true)
        await drainMainActor()

        XCTAssertEqual(player.status, .ended)
        XCTAssertEqual(finishes, 1)
        XCTAssertFalse(engine.isPlaying)
    }

    private var entryID: ItemID { try! ItemID(rawValue: "audio-run-test") }

    private func item(_ file: URL) -> LibraryPlayer.Item {
        LibraryPlayer.Item(entryID: entryID, title: "Test", showTitle: "Test show", fileURL: file)
    }

    private func makeRig(
        decoderFactory: @escaping (URL) throws -> AVAudioPlayer = { try AVAudioPlayer(contentsOf: $0) }
    ) throws -> (LibraryPlayer, LibraryAudioEngine, URL) {
        let file = scratch.appendingPathComponent("tone.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        buffer.floatChannelData?[0].initialize(repeating: 0, count: 16_000)
        let writer = try AVAudioFile(forWriting: file, settings: format.settings)
        try writer.write(from: buffer)

        let engine = LibraryAudioEngine(decoderFactory: decoderFactory)
        let player = LibraryPlayer(
            engine: engine,
            session: RuntimeFakeSession(),
            nowPlaying: RuntimeFakeNowPlaying(),
            remoteCommands: RuntimeFakeRemote(),
            sessionEvents: RuntimeFakeEvents(),
            tickInterval: .seconds(3_600)
        )
        return (player, engine, file)
    }

    private func drainMainActor() async {
        await Task { @MainActor in }.value
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }
}
