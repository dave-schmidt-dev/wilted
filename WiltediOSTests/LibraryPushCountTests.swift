import Foundation
import UIKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary
import WiltedPlayback
import XCTest
@testable import WiltediOS

private final class PushCountEngine: ListenerAudioEngine, @unchecked Sendable {
    var duration = 600.0
    var currentTime = 0.0
    var isPlaying = false
    func load(url: URL) throws {}
    func load(url: URL, completionGeneration: UInt64) throws {}
    func play() -> Bool { isPlaying = true; return true }
    func pause() { isPlaying = false }
    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64) -> Void) {}
}

private final class PushCountSession: ListenerAudioSession, @unchecked Sendable {
    func activate() throws {}
    func deactivate() {}
}

private final class PushCountNowPlaying: ListenerNowPlaying, @unchecked Sendable {
    func update(title: String, duration: Double, position: Double, rate: Double) {}
    func clear() {}
}

@MainActor private final class PushCountRemote: LibraryRemoteCommands {
    func install(handler: @escaping @MainActor (LibraryRemoteCommand) -> Bool) {}
    func setSkipIntervals(back: TimeInterval, forward: TimeInterval) {}
}

@MainActor private final class PushCountEvents: LibrarySessionEvents {
    func observe(_ handler: @escaping @MainActor (LibrarySessionEvent) -> Void) {}
}

private final class PushCountClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ start: Date) { value = start }

    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

/// Every silent-push callback appends one archive line through the transport's existing counters,
/// with the count since launch and whether the round it prompted returned new data.
@MainActor
final class LibraryPushCountTests: XCTestCase {
    func testThreeSilentPushCallbacksWriteThreeArchiveLinesWithCountAndNewData() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-count-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archiveURL = folder.appendingPathComponent("cloudkit-operations.log")
        let clock = PushCountClock(Date(timeIntervalSince1970: 1_800_000_000))
        let counters = CloudKitOperationCounters(
            clock: { clock.now }, startLoggingTask: false,
            archive: CloudKitOperationArchive(url: archiveURL))
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server)
        let phone = InMemoryLibraryTransport(deviceID: "phone", server: server)
        let suite = "library-push-count-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let model = LibraryAppModel(
            transport: phone, store: InMemoryLibraryStore(), deviceID: "phone",
            preferences: defaults, now: { clock.now }, timeZone: TimeZone(identifier: "UTC")!,
            operationCounters: counters)
        let player = LibraryPlayer(
            engine: PushCountEngine(), session: PushCountSession(), nowPlaying: PushCountNowPlaying(),
            remoteCommands: PushCountRemote(), sessionEvents: PushCountEvents(), tickInterval: .seconds(3600))
        let handler = LibraryPushHandler()
        let runtime = LibraryRuntime(
            model: model, player: player, settings: LibrarySettingsStore(defaults: defaults),
            pushHandler: handler)
        await runtime.prepare()

        let showID = try ItemID(rawValue: "show")
        let entryID = try ItemID(rawValue: "ep-1")
        let entry = try LibraryEntry(
            id: entryID, kind: .podcastEpisode, sourceID: showID, title: "One", summary: "",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 600)
        _ = try await mac.push(changes: [
            PendingLibraryChange(
                localSeq: 1, change: .source(LibrarySource(id: showID, kind: .podcastFeed, title: "Show")),
                baseVersion: 0),
            PendingLibraryChange(localSeq: 2, change: .entry(entry), baseVersion: 0),
            PendingLibraryChange(
                localSeq: 3, change: .slot(try QueueSlot(entryID: entryID, sortKey: 0)), baseVersion: 0),
        ])

        let first = await handler.receiveSilentPush()
        XCTAssertEqual(first, .newData)
        let second = await handler.receiveSilentPush()
        XCTAssertEqual(second, .noData)

        clock.advance(SyncCadence.phoneIdlePushInterval + 1)
        let secondEntryID = try ItemID(rawValue: "ep-2")
        let secondEntry = try LibraryEntry(
            id: secondEntryID, kind: .podcastEpisode, sourceID: showID, title: "Two", summary: "",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 600)
        _ = try await mac.push(changes: [
            PendingLibraryChange(localSeq: 4, change: .entry(secondEntry), baseVersion: 0),
            PendingLibraryChange(
                localSeq: 5, change: .slot(try QueueSlot(entryID: secondEntryID, sortKey: 1)), baseVersion: 0),
        ])
        let third = await handler.receiveSilentPush()
        XCTAssertEqual(third, .newData)

        let lines = try String(contentsOf: archiveURL, encoding: .utf8)
            .split(separator: "\n").map(String.init).filter { $0.contains("silent-push ") }
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("count=1"), lines[0])
        XCTAssertTrue(lines[0].contains("newData=true"), lines[0])
        XCTAssertTrue(lines[1].contains("count=2"), lines[1])
        XCTAssertTrue(lines[1].contains("newData=false"), lines[1])
        XCTAssertTrue(lines[2].contains("count=3"), lines[2])
        XCTAssertTrue(lines[2].contains("newData=true"), lines[2])
        for line in lines {
            XCTAssertTrue(line.contains("newData="), line)
        }
    }
}
