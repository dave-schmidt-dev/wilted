import CryptoKit
import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedPlayback
import XCTest
@testable import WiltediOS

// MARK: - Doubles (internal so Settings tests can reuse the rig)

final class InterruptionEngine: ListenerAudioEngine, LibraryRateAdjustable,
    LibraryRunAwareCompletingAudioEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var _time = 0.0
    private var _playing = false
    private var generation: UInt64 = 0
    private var playbackRunID: UInt64?
    private var successfulCompletions: Set<UInt64> = []
    private var completion: (@Sendable (UInt64, Bool) -> Void)?
    private var runCompletion: (@Sendable (UInt64, UInt64?, Bool) -> Void)?
    var duration = 600.0
    var rate: Float = 1
    var currentTime: Double {
        get { lock.withLock { _time } }
        set { lock.withLock { _time = newValue } }
    }
    var isPlaying: Bool {
        get { lock.withLock { _playing } }
        set { lock.withLock { _playing = newValue } }
    }
    func load(url: URL) throws { try load(url: url, completionGeneration: 0) }
    func load(url: URL, completionGeneration: UInt64) throws {
        lock.withLock { generation = completionGeneration; _time = 0 }
    }
    func play() -> Bool { isPlaying = true; return true }
    func pause() { isPlaying = false }
    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64) -> Void) {}
    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64, Bool) -> Void) { completion = handler }
    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64, UInt64?, Bool) -> Void) { runCompletion = handler }
    func setPlaybackRunID(_ runID: UInt64?) -> Bool {
        lock.withLock {
            playbackRunID = runID
            successfulCompletions.removeAll()
        }
        return true
    }
    func consumeSuccessfulCompletion(for runID: UInt64) -> Bool {
        lock.withLock { successfulCompletions.remove(runID) != nil }
    }
    func finishNaturally(reportingRun reportedRunID: UInt64? = nil, successfully: Bool = true) {
        let report = lock.withLock { () -> (UInt64, UInt64?, (@Sendable (UInt64, UInt64?, Bool) -> Void)?, (@Sendable (UInt64, Bool) -> Void)?) in
            _time = duration
            _playing = false
            let runID = reportedRunID ?? playbackRunID
            if successfully, runID == playbackRunID, let runID { successfulCompletions.insert(runID) }
            return (generation, runID, runCompletion, completion)
        }
        report.2?(report.0, report.1, successfully)
        report.3?(report.0, successfully)
    }
}

final class InterruptionSession: ListenerAudioSession, @unchecked Sendable {
    private(set) var activations = 0
    private(set) var deactivations = 0
    func activate() throws { activations += 1 }
    func deactivate() { deactivations += 1 }
}

final class InterruptionNowPlaying: ListenerNowPlaying, @unchecked Sendable {
    private(set) var infos: [ListenerNowPlayingInfo] = []
    func update(title: String, duration: Double, position: Double, rate: Double) {}
    func update(_ info: ListenerNowPlayingInfo) { infos.append(info) }
    func clear() {}
}

@MainActor final class InterruptionRemote: LibraryRemoteCommands {
    private(set) var handler: (@MainActor (LibraryRemoteCommand) -> Bool)?
    func install(handler: @escaping @MainActor (LibraryRemoteCommand) -> Bool) { self.handler = handler }
}

@MainActor final class InterruptionEvents: LibrarySessionEvents {
    private var handler: (@MainActor (LibrarySessionEvent) -> Void)?
    func observe(_ handler: @escaping @MainActor (LibrarySessionEvent) -> Void) { self.handler = handler }
    func send(_ event: LibrarySessionEvent) { handler?(event) }
}

/// Never speaks: records what it was asked and finishes only when a test says so.
@MainActor final class StubSpeaker: LibrarySpeaking {
    var canStart = true
    var canSpeakBulletins = true
    var declinedBulletinIDs: Set<String> = []
    var onDecline: (@MainActor (Bulletin) -> Void)?
    var expectedPlaybackDuration: TimeInterval?
    private(set) var spoken: [String] = []
    private(set) var spokenBulletins: [Bulletin] = []
    private(set) var preparedBulletins: [Bulletin] = []
    private(set) var preparedAudioRefreshes = 0
    private(set) var stops = 0
    var bulletinAudioIssueMessage: String?
    private(set) var bulletinAudioRetries: [Bulletin] = []
    private var finish: (@MainActor () -> Void)?

    func prepare(_ bulletin: Bulletin) { preparedBulletins.append(bulletin) }
    func refreshPreparedAudio() async { preparedAudioRefreshes += 1 }
    func bulletinAudioIssue(for bulletin: Bulletin) -> String? { bulletinAudioIssueMessage }
    func retryBulletinAudio(_ bulletin: Bulletin) {
        bulletinAudioRetries.append(bulletin)
        bulletinAudioIssueMessage = nil
    }
    func canSpeak(_ bulletin: Bulletin) -> Bool { canSpeakBulletins }

    func speak(_ bulletin: Bulletin, onFinish: @escaping @MainActor () -> Void) -> Bool {
        guard canStart else { return false }
        guard !declinedBulletinIDs.contains(bulletin.id) else { onDecline?(bulletin); return false }
        spokenBulletins.append(bulletin)
        return speak(bulletin.text, onFinish: onFinish)
    }

    func speak(_ text: String, onFinish: @escaping @MainActor () -> Void) -> Bool {
        guard canStart else { return false }
        spoken.append(text)
        finish = onFinish
        return true
    }
    func stop() { stops += 1; finish = nil }
    func completeSpeech() { let callback = finish; finish = nil; callback?() }
}

final class StubMonitor: LibraryAlertMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }
    func record(_ event: String) { lock.withLock { _events.append(event) } }
    func start() async { record("start") }
    func stop() async { record("stop") }
    func setCoordinates(lat: Double, lon: Double) async { record("coords \(lat),\(lon)") }
    func clearCoordinates() async { record("clear") }
    var activeAlertIDs: Set<String> { [] }
}

actor InterruptionWatchdogRecorder {
    private var durations: [Duration] = []
    func record(_ duration: Duration) { durations.append(duration) }
    func first() -> Duration? { durations.first }
}

@MainActor final class InterruptionLocationManager: LibraryLocationManaging {
    var authorization: LibraryLocationAuthorization = .authorized
    var onAuthorizationChange: (() -> Void)?
    var onFix: ((Double, Double, Date) -> Void)?
    var onFailure: (() -> Void)?
    private(set) var fixRequests = 0
    func requestWhenInUseAuthorization() {}
    func requestOneShotFix() { fixRequests += 1 }
}

func interruptionBulletin(_ id: String = "headline-1", kind: BulletinKind = .headline) -> Bulletin {
    try! Bulletin(
        id: id, kind: kind, text: "Spoken text for \(id).", severity: .extreme,
        issuedAt: Date(timeIntervalSinceNow: -60), expiresAt: Date(timeIntervalSinceNow: 3600))
}

// MARK: - Rig

final class InterruptionTestClock {
    private(set) var now = Date(timeIntervalSince1970: 1_000)

    func advance(_ seconds: TimeInterval) {
        now.addTimeInterval(seconds)
    }
}

@MainActor
struct InterruptionRig {
    let player: LibraryPlayer
    let engine: InterruptionEngine
    let session: InterruptionSession
    let nowPlaying: InterruptionNowPlaying
    let remote: InterruptionRemote
    let events: InterruptionEvents
    let speaker: StubSpeaker
    let previewSpeaker: StubSpeaker
    let playingPreviewSpeaker: StubSpeaker
    let controller: LibraryInterruptionController
    let location: InterruptionLocationManager
    let monitor: StubMonitor
    let monitorsMade: () -> Int
    let adBreakSeams: () -> [Double]
    let advanceClock: (TimeInterval) -> Void
    let item = LibraryPlayer.Item(
        entryID: try! ItemID(rawValue: "entry-1"), title: "Episode One", showTitle: "Show",
        fileURL: URL(fileURLWithPath: "/nonexistent/interruption-test.mp3"))

    /// Starts `item` at `position` and waits until the controller knows its revision.
    func play(at position: Double = 42) async {
        XCTAssertTrue(player.start(item, at: position))
        for _ in 0..<200 where !controller.hasRevision { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(controller.hasRevision)
        player.position = position
    }

    func crossAdBreak(to position: Double? = nil, advancesClock: Bool = true) {
        let target = position ?? ((adBreakSeams().first { $0 > player.position } ?? player.position) + 0.25)
        if advancesClock, target > player.position {
            advanceClock((target - player.position) / player.rate)
        }
        engine.currentTime = target
        player.position = target
    }
}

@MainActor
func makeInterruptionRig(
    channel: LibraryBulletins?, defaults: UserDefaults, tick: Duration = .seconds(3600),
    foreground: Bool = true,
    speaker suppliedSpeaker: StubSpeaker? = nil,
    adBreakSeams seams: [Double] = [42.5],
    adBreakSeamProvider: (() -> [Double])? = nil,
    now: (() -> Date)? = nil,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(3600))
    }
) -> InterruptionRig {
    let engine = InterruptionEngine(), session = InterruptionSession(), nowPlaying = InterruptionNowPlaying()
    let remote = InterruptionRemote(), events = InterruptionEvents(), speaker = suppliedSpeaker ?? StubSpeaker()
    let previewSpeaker = StubSpeaker(), playingPreviewSpeaker = StubSpeaker()
    let player = LibraryPlayer(
        engine: engine, session: session, nowPlaying: nowPlaying, remoteCommands: remote,
        sessionEvents: events, tickInterval: tick)
    let location = InterruptionLocationManager()
    let monitor = StubMonitor()
    var made = 0
    let revision = try! RevisionID(rawValue: "rev-1")
    let adBreakSeams = { adBreakSeamProvider?() ?? seams }
    let testClock = InterruptionTestClock()
    let usesTestClock: Bool
    let nowProvider: () -> Date
    if let now {
        usesTestClock = false
        nowProvider = now
    } else {
        usesTestClock = true
        nowProvider = { testClock.now }
    }
    let controller = LibraryInterruptionController(
        player: player,
        dependencies: .init(
            speaker: speaker, previewSpeaker: previewSpeaker, playingPreviewSpeaker: playingPreviewSpeaker,
            preferences: LibraryInterruptionPreferences(defaults: defaults),
            fetchBulletins: { channel },
            makeMonitor: { _ in made += 1; return monitor },
            location: LibraryLocationProvider(manager: location),
            adBreakSeams: { _, _ in adBreakSeams() },
            revision: { _ in revision },
            now: nowProvider, isForeground: { foreground }, sleep: sleep))
    return InterruptionRig(
        player: player, engine: engine, session: session, nowPlaying: nowPlaying, remote: remote, events: events,
        speaker: speaker, previewSpeaker: previewSpeaker, playingPreviewSpeaker: playingPreviewSpeaker,
        controller: controller, location: location, monitor: monitor, monitorsMade: { made },
        adBreakSeams: adBreakSeams,
        advanceClock: usesTestClock ? { testClock.advance($0) } : { _ in })
}

func headlineChannel(alerts: Bool = false) -> LibraryBulletins {
    try! LibraryBulletins(alertsEnabled: alerts, headlinesEnabled: true, headlines: [interruptionBulletin()])
}


// MARK: - Model rig

/// A phone model attached to the interruption rig's player, with the item cached and a takeover published.
@MainActor
struct HandoffSpeechRig {
    let model: LibraryAppModel
    let rig: InterruptionRig
    let mac: InMemoryLibraryTransport
    let scratch: URL

    static func make(defaults: UserDefaults) async throws -> HandoffSpeechRig {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("interruption-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
        let phone = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner")
        let entryID = rig.item.entryID
        let entry = try LibraryEntry(
            id: entryID, kind: .podcastEpisode, sourceID: entryID, title: "Episode", summary: "",
            publishedAt: Date(timeIntervalSince1970: 0), durationSeconds: 600)
        _ = try await mac.push(changes: [
            PendingLibraryChange(localSeq: 1, change: .entry(entry), baseVersion: 0),
            PendingLibraryChange(localSeq: 2, change: .slot(try QueueSlot(entryID: entryID, sortKey: 0)), baseVersion: 0),
        ])
        let mirror = FileLibraryStore(url: scratch.appendingPathComponent("mirror.json"))
        try await PreparedMediaFixture.bootstrap(mirror, transport: phone)
        let cache = FileMediaCache(rootURL: scratch.appendingPathComponent("cache"))
        let payload = Data((0..<2_000).map { UInt8($0 % 251) })
        let file = scratch.appendingPathComponent("audio")
        try payload.write(to: file)
        let hash = MediaHash.prefix + SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let offer = try PreparedMediaFixture.certified(LibraryMediaOffer(
            entryID: entryID, revisionID: RevisionID(rawValue: "rev-1"), contentHash: hash,
            byteCount: Int64(payload.count), mediaType: "audio/mp4", durationSeconds: 600))
        _ = try await PreparedMediaFixture.adopt(into: cache, verifiedFile: file, for: offer, owner: "fixture-owner")
        let model = LibraryAppModel(
            transport: phone, store: mirror, deviceID: "phone", mediaCache: cache,
            handoffTiming: LibraryHandoffTiming(sleep: { _ in try await Task.sleep(for: .seconds(3600)) }, settleSleep: { _ in }),
            timeZone: TimeZone(identifier: "UTC")!)
        model.attachPlayer(rig.player)
        await model.refresh()
        let cachedEntries = await cache.cachedEntries()
        let cached = try XCTUnwrap(cachedEntries[entryID])
        let item = LibraryPlayer.Item(entryID: entryID, title: "Episode", showTitle: "Show", fileURL: cached.url)
        XCTAssertTrue(rig.player.start(item, at: 42))
        for _ in 0..<200 where !rig.controller.hasRevision { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<400 where !model.handoffState.reportedPlaying { try await Task.sleep(for: .milliseconds(5)) }
        rig.player.position = 42
        return HandoffSpeechRig(model: model, rig: rig, mac: mac, scratch: scratch)
    }

    func phoneRecord() async throws -> DevicePlaybackPosition {
        let records = try await mac.fetchDeviceRecords()
        return try XCTUnwrap(records.nowPlaying.first { $0.record.deviceID == "phone" }?.record)
    }
}
