import CryptoKit
import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedPlayback
import XCTest
@testable import WiltediOS

/// An engine that counts loads and can refuse to play, like a route the system will not open.
private final class CommandEngine: ListenerAudioEngine, LibraryRateAdjustable, @unchecked Sendable {
    var duration = 600.0
    var currentTime = 0.0
    var isPlaying = false
    var rate: Float = 1
    var refusesPlay = false
    private(set) var loads = 0
    func load(url: URL) throws { loads += 1 }
    func load(url: URL, completionGeneration: UInt64) throws { loads += 1 }
    func play() -> Bool {
        guard !refusesPlay else { return false }
        isPlaying = true
        return true
    }
    func pause() { isPlaying = false }
    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64) -> Void) {}
}

/// The phone's start ownership (Task 3.2): pending, duplicate and supersession rules applied before
/// the cache lookup, and an explicit outcome for every start. Each test names its
/// scenario ID from the retired Batch 1 prototype.
@MainActor
final class LibraryPlaybackCommandTests: XCTestCase {
    private struct Rig {
        let model: LibraryAppModel
        let player: LibraryPlayer
        let engine: CommandEngine
        let cache: GatedMediaCache
        let mac: InMemoryLibraryTransport
        let slotVersions: [ItemID: UInt64]

        @MainActor func row(_ raw: String) throws -> LibraryRow {
            let row = model.queued.first { $0.id.rawValue == raw }
            return try XCTUnwrap(row)
        }
    }

    private var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("playback-command-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: scratch) }

    private func id(_ raw: String) -> ItemID { try! ItemID(rawValue: raw) }

    /// Episodes "a" and "b" queued and both on the phone; the cache can hold its next lookup.
    /// `cacheFolder` names the audio cache folder, so a table test can build one isolated rig per case.
    private func makeRig(firstID: String = "a", chapterRevision: String? = nil, cacheFolder: String = "cache") async throws -> Rig {
        let suite = "wilted.command.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
        let show = LibrarySource(id: id("show"), kind: .podcastFeed, title: "The Show")
        var changes: [LibraryChange] = [.source(show)]
        let files = FileMediaCache(rootURL: scratch.appendingPathComponent(cacheFolder))
        let payload = Data((0..<2_000).map { UInt8($0 % 251) })
        let hash = MediaHash.prefix + SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        for (offset, raw) in [firstID, "b"].enumerated() {
            let entry: LibraryEntry
            if raw == firstID, let chapterRevision {
                let chapters = try LibraryPodcastChapters(
                    entryID: id(raw), revisionID: RevisionID(rawValue: chapterRevision),
                    chapters: [PodcastChapterMark(title: "Opening", startSeconds: 0)])
                entry = try LibraryEntry.podcastEpisode(
                    id: id(raw), sourceID: show.id, title: "Episode \(raw.uppercased())", summary: "",
                    publishedAt: Date(timeIntervalSince1970: 1_600_000_000 + Double(offset) * 86_400), durationSeconds: 600,
                    payload: PodcastEpisodePayload(
                        enclosureURL: URL(string: "https://media.example.test/\(raw).mp3")!,
                        preparedChapters: chapters))
            } else {
                entry = try LibraryEntry(
                    id: id(raw), kind: .podcastEpisode, sourceID: show.id, title: "Episode \(raw.uppercased())", summary: "",
                    publishedAt: Date(timeIntervalSince1970: 1_600_000_000 + Double(offset) * 86_400), durationSeconds: 600)
            }
            changes.append(.entry(entry))
            changes.append(.slot(try QueueSlot(entryID: id(raw), sortKey: Double(offset))))

        }
        let pushed = try await mac.push(changes: changes.enumerated().map {
            PendingLibraryChange(localSeq: UInt64($0.offset + 1), change: $0.element, baseVersion: 0)
        })
        let phone = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner")
        let mirror = FileLibraryStore(url: scratch.appendingPathComponent("mirror-" + UUID().uuidString + ".json"))
        try await PreparedMediaFixture.bootstrap(mirror, transport: phone)
        for raw in [firstID, "b"] {
            let file = scratch.appendingPathComponent(UUID().uuidString)
            try payload.write(to: file)
            _ = try await PreparedMediaFixture.adopt(into: files, verifiedFile: file, for: try PreparedMediaFixture.certified(LibraryMediaOffer(
                entryID: id(raw), revisionID: try RevisionID(rawValue: "rev-1"), contentHash: hash,
                byteCount: Int64(payload.count), mediaType: "audio/mp4", durationSeconds: 600)), owner: "fixture-owner")
        }
        let cache = GatedMediaCache(files)
        let engine = CommandEngine()
        let player = LibraryPlayer(
            engine: engine, session: RuntimeFakeSession(), nowPlaying: RuntimeFakeNowPlaying(),
            remoteCommands: RuntimeFakeRemote(), sessionEvents: RuntimeFakeEvents(), tickInterval: .seconds(3600))
        let model = LibraryAppModel(
            transport: phone, store: mirror, deviceID: "phone", mediaCache: cache,
            handoffTiming: LibraryHandoffTiming(
                observeInterval: SyncCadence.phoneObserveInterval, sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
                settleSleep: { _ in }),
            preferences: defaults, now: { Date(timeIntervalSince1970: 1_700_000_000) })
        model.attachPlayer(player)
        await model.refresh()
        let slotVersions = Dictionary(uniqueKeysWithValues: pushed.acknowledged.filter { $0.key.kind == .slot }.map { ($0.key.id, $0.version) })
        return Rig(model: model, player: player, engine: engine, cache: cache, mac: mac, slotVersions: slotVersions)
    }

    private func eventually(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await !condition() {
            if ContinuousClock.now >= deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Lets queued main-actor work (handoff syncs, position saves) finish, so the next armed
    /// lookup is the start's own.
    private func settle(_ rig: Rig) async {
        await settleOnClock()
        await rig.model.waitForHandoff()
    }

    func testStartCarriesPodcastChaptersOnlyForTheExactCachedRevision() async throws {
        let matching = try await makeRig(chapterRevision: "rev-1")
        let matchingRow = try matching.row("a")
        let matchingOutcome = await matching.model.startCached(matchingRow, kind: .select)
        XCTAssertEqual(matchingOutcome, .started)
        XCTAssertEqual(matching.player.item?.podcastChapters.map(\.title), ["Opening"])

        let stale = try await makeRig(chapterRevision: "older-revision")
        let staleRow = try stale.row("a")
        let staleOutcome = await stale.model.startCached(staleRow, kind: .select)
        XCTAssertEqual(staleOutcome, .started)
        XCTAssertTrue(stale.player.item?.podcastChapters.isEmpty == true,
                      "chapter marks from a replaced prepared revision cannot steer this file")
    }

    /// A start whose cache lookup is held, then finds the captured file damaged, fails with missing media before
    /// the engine is touched. Each case gets its own rig and audio cache folder.
    func testSameSizeCorruptionDuringLookupFailsBeforeLoad() async throws {
        let damages: [(label: String, apply: (_ rig: Rig, _ row: LibraryRow, _ file: URL) async throws -> Void)] = [
            ("same-size corruption", { _, _, file in
                try Data(repeating: 42, count: 2_000).write(to: file)
            }),
            ("deleted", { rig, row, file in
                try await rig.cache.remove(entryID: row.id)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "deleted: the file is gone")
            }),
            ("unreadable", { _, _, file in
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
                XCTAssertFalse(FileManager.default.isReadableFile(atPath: file.path), "unreadable: the fixture is actually unreadable")
            }),
            ("directory in its place", { _, _, file in
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            }),
        ]
        for damage in damages {
            var restorable: URL?
            defer { if let restorable { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: restorable.path) } }
            do {
                let rig = try await makeRig(cacheFolder: "cache-\(damage.label.replacingOccurrences(of: " ", with: "-"))")
                let row = try rig.row("a")
                let cached = await rig.cache.cachedEntries()
                let file = try XCTUnwrap(cached[row.id]?.url, damage.label)
                restorable = file
                let start = try await heldStart(rig) { await rig.model.startCached(row, kind: .select) }
                try await damage.apply(rig, row, file)
                await rig.cache.release()
                let outcome = await start.value
                XCTAssertEqual(outcome, .failed(.missingMedia), damage.label)
                XCTAssertEqual(
                    rig.model.playbackCommand, .failed(entryID: row.id, title: row.title, failure: .missingMedia), damage.label)
                XCTAssertNil(rig.player.item, damage.label)
                XCTAssertEqual(rig.engine.loads, 0, damage.label)
                XCTAssertFalse(rig.engine.isPlaying, damage.label)
            } catch {
                XCTFail("\(damage.label): the case could not run: \(error)")
            }
        }
    }

    /// Starts `row` with its cache lookup held, and returns once the start is pending.
    private func heldStart(
        _ rig: Rig, _ start: @escaping @MainActor () async -> LibraryStartOutcome
    ) async throws -> Task<LibraryStartOutcome, Never> {
        await rig.cache.arm()
        let task = Task { @MainActor in await start() }
        try await eventually("the start to be inside its cache lookup") { await rig.cache.isHeld }
        return task
    }

    // MARK: Pending (PLAY-DELAY)

    func testAStartIsPendingBeforeItsCacheLookupReturnsAndClearsWhenItPlays() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        let start = try await heldStart(rig) { await rig.model.playCached(row) }
        XCTAssertEqual(rig.model.playbackCommand, .starting(entryID: id("a"), title: "Episode A"))
        XCTAssertEqual(rig.model.playbackCommand?.text, "Starting playback…")
        XCTAssertNil(rig.player.item, "nothing reaches the player while the file is looked up")

        await rig.cache.release()
        let outcome = await start.value
        XCTAssertEqual(outcome, .started)
        XCTAssertNil(rig.model.playbackCommand)
        XCTAssertTrue(rig.player.isPlaying)
    }

    func testShowSpeedStartsFreshEpisodeAndPausedResumeKeepsTheChosenRate() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        let showID = try XCTUnwrap(row.showID)
        rig.model.showPlaybackSpeeds[showID.rawValue] = try LibraryShowPlaybackSpeed(
            feedID: showID, speed: 1.5, revision: 1)

        let started = await rig.model.startCached(row, kind: .select)
        XCTAssertEqual(started, .started)
        XCTAssertEqual(rig.engine.rate, 1.5, "a fresh episode uses its show's Mac-authoritative speed")

        rig.player.pause(reason: "test")
        rig.player.setRate(1.75)
        let resumed = await rig.model.startCached(row, kind: .select)
        XCTAssertEqual(resumed, .resumed)
        XCTAssertEqual(rig.engine.rate, 1.75, "resuming the loaded paused episode keeps its current speed")
    }

    func testFreshStartUsesPendingShowStartOffset() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        let showID = try XCTUnwrap(row.showID)
        rig.model.showStartOffsets[showID.rawValue] = try LibraryShowStartOffset(feedID: showID, seconds: 10, revision: 1)
        rig.model.showStartOffsetCommands[showID.rawValue] = .init(intent: try LibraryIntent.setShowStartOffset(
            feedID: showID, seconds: 45, basedOnRevision: 1, deviceID: "phone", id: "pending-offset"), sentAt: nil)

        let started = await rig.model.startCached(row, kind: .select)
        XCTAssertEqual(started, .started)
        XCTAssertEqual(rig.player.position, 45, "a fresh start uses the pending offset, not the stale stats value")
    }

    // MARK: Duplicate and supersession (RACE phone/carplay)

    func testASecondPressWhileStartingJoinsTheOneAttemptInsteadOfTogglingItOff() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        let first = try await heldStart(rig) { await rig.model.playCached(row) }
        let second = Task { @MainActor in await rig.model.playCached(row) }
        // Let the second press reach its join (the main actor runs it in turn); released too early it would find a
        // finished start and pause it, and the outcomes below would show that.
        for _ in 0..<20 { await Task.yield() }
        await rig.cache.release()

        let outcomes = [await first.value, await second.value]
        XCTAssertEqual(outcomes, [.started, .started], "both presses report the one start")
        XCTAssertEqual(rig.engine.loads, 1, "a duplicate press makes no second attempt")
        XCTAssertTrue(rig.player.isPlaying, "the second press did not toggle the new start off")
    }

    func testANewerSelectionSupersedesThePendingStart() async throws {
        let rig = try await makeRig()
        let (a, b) = (try rig.row("a"), try rig.row("b"))
        let older = try await heldStart(rig) { await rig.model.playCached(a) }

        let newer = await rig.model.playCached(b)
        XCTAssertEqual(newer, .started)
        await rig.cache.release()

        let outcome = await older.value
        XCTAssertEqual(outcome, .superseded)
        XCTAssertEqual(rig.player.item?.entryID, id("b"), "the superseded start never replaced the newer one")
        XCTAssertTrue(rig.player.isPlaying)
        XCTAssertEqual(rig.engine.loads, 1)
    }

    func testASystemPauseCancelsThePendingStart() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        let start = try await heldStart(rig) { await rig.model.playCachedWithoutToggling(row) }
        rig.player.pause()   // the lock screen or a headset, while the file is looked up
        XCTAssertNil(rig.model.playbackCommand, "the pause ends the pending state at once")
        await rig.cache.release()

        let outcome = await start.value
        XCTAssertEqual(outcome, .superseded)
        XCTAssertNil(rig.player.item)
        XCTAssertFalse(rig.player.isPlaying)
    }

    func testASeekOnTheLoadedEpisodeSupersedesAPendingStartAndKeepsItPaused() async throws {
        let rig = try await makeRig()
        let (a, b) = (try rig.row("a"), try rig.row("b"))
        await rig.model.playCached(b)
        rig.player.pause()
        await settle(rig)

        let start = try await heldStart(rig) { await rig.model.playCachedWithoutToggling(a) }
        rig.player.seek(to: 120)
        await rig.cache.release()

        let outcome = await start.value
        XCTAssertEqual(outcome, .superseded)
        XCTAssertEqual(rig.player.item?.entryID, id("b"))
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertEqual(rig.player.position, 120)
    }

    func testAnAutomaticStartNeverSupersedesThePendingManualOne() async throws {
        let rig = try await makeRig()
        let (a, b) = (try rig.row("a"), try rig.row("b"))
        let manual = try await heldStart(rig) { await rig.model.playCached(a) }

        let automatic = await rig.model.startCached(b, kind: .automatic)
        XCTAssertEqual(automatic, .superseded, "auto-continue yields to the listener's pending command")
        await rig.cache.release()

        let outcome = await manual.value
        XCTAssertEqual(outcome, .started)
        XCTAssertEqual(rig.player.item?.entryID, id("a"))
    }

    func testQueueRemovalDuringLookupDeclinesANewLoad() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        let before = await rig.cache.cachedEntries()
        let originalFile = try XCTUnwrap(before[id("a")]?.url)
        let originalBytes = try Data(contentsOf: originalFile)
        let start = try await heldStart(rig) { await rig.model.playCachedWithoutToggling(row) }
        try await removeSlot("a", in: rig)
        let cached = await rig.cache.cachedEntries()
        XCTAssertNotNil(cached[id("a")]?.preparation, "Queue removal retains proof while denying playback")
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalFile.path))
        XCTAssertEqual(try Data(contentsOf: originalFile), originalBytes, "retained bytes do not grant playback permission")
        await rig.cache.release()
        let outcome = await start.value
        XCTAssertEqual(outcome, .superseded, "Queue withdrawal invalidates the pending start token")
        XCTAssertNil(rig.player.item)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(rig.engine.loads, 0)
        XCTAssertNil(rig.model.playbackCommand)
    }

    func testQueueRemovalDuringLookupDeclinesLoadedPausedResume() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        await rig.model.playCachedWithoutToggling(row)
        rig.player.pause()
        await settle(rig)
        let suffix = rig.model.handoffState.forwardSequenceIDs
        let originalFile = try XCTUnwrap(rig.player.item?.fileURL)
        let originalBytes = try Data(contentsOf: originalFile)
        let start = try await heldStart(rig) { await rig.model.playCachedWithoutToggling(row) }
        try await removeSlot("a", in: rig)
        await rig.cache.release()
        let outcome = await start.value
        XCTAssertEqual(outcome, .superseded, "confirmed removal invalidated the pending loaded resume")
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.player.status, .idle)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(rig.engine.loads, 1)
        XCTAssertEqual(rig.model.handoffState.forwardSequenceIDs, suffix)
        let cached = await rig.cache.cachedEntries()
        XCTAssertNotNil(cached[id("a")]?.preparation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalFile.path))
        XCTAssertEqual(try Data(contentsOf: originalFile), originalBytes)
    }

    func testEligibleLoadedPausedResumeAfterHeldLookupKeepsManualSuffix() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        await rig.model.playCachedWithoutToggling(row)
        rig.player.pause()
        await settle(rig)
        let suffix = rig.model.handoffState.forwardSequenceIDs
        let start = try await heldStart(rig) { await rig.model.playCachedWithoutToggling(row) }
        await rig.cache.release()
        let outcome = await start.value
        XCTAssertEqual(outcome, .resumed)
        XCTAssertTrue(rig.engine.isPlaying)
        XCTAssertEqual(rig.engine.loads, 1)
        XCTAssertEqual(rig.model.handoffState.forwardSequenceIDs, suffix)
    }

    private func removeSlot(_ raw: String, in rig: Rig) async throws {
        let entryID = id(raw)
        let version = try XCTUnwrap(rig.slotVersions[entryID])
        let result = try await rig.mac.push(changes: [PendingLibraryChange(
            localSeq: 100, change: .slotRemoved(entryID: entryID), baseVersion: version)])
        XCTAssertTrue(result.failures.isEmpty)
        await rig.model.refresh()
        XCTAssertFalse(rig.model.queued.contains { $0.id == entryID })
        XCTAssertNotEqual(rig.model.mediaState(for: entryID), .onPhone)
        let inventory = await rig.cache.cachedEntries()
        XCTAssertNotNil(inventory[entryID]?.preparation, "Queue-only removal preserves proof for Restore")
        let admitted = await rig.model.verifiedCachedMedia(entryID, token: rig.model.beginExternalStart())
        XCTAssertNil(admitted, "Current queue membership is required independently of retained proof")
    }

    // MARK: Primary toggle stays separate

    func testThePrimaryToggleStillPausesAndAnExplicitPlayNeverDoes() async throws {
        let rig = try await makeRig()
        let row = try rig.row("a")
        let started = await rig.model.playCached(row)
        let again = await rig.model.playCachedWithoutToggling(row)
        let paused = await rig.model.playCached(row)
        XCTAssertEqual(rig.player.status, .paused)
        let resumed = await rig.model.playCached(row)
        XCTAssertEqual([started, again, paused, resumed], [.started, .alreadyPlaying, .paused, .resumed])
        XCTAssertTrue(rig.player.isPlaying)
        XCTAssertEqual(rig.engine.loads, 1)
    }

    // MARK: Failures (PLAY-FAIL, PLAY-MISSING, FAIL phone)

    func testARefusedEngineReportsTheFailureAndRetryPlaysOnceItIsAccepted() async throws {
        let rig = try await makeRig()
        rig.engine.refusesPlay = true
        let outcome = await rig.model.playCached(try rig.row("a"))
        XCTAssertEqual(outcome, .failed(.engineRefused))
        XCTAssertEqual(rig.model.playbackCommand, .failed(entryID: id("a"), title: "Episode A", failure: .engineRefused))
        XCTAssertEqual(rig.model.playbackCommand?.text, "Playback refused. Your position is kept.")
        XCTAssertEqual(rig.player.status, .failed("The audio engine refused to play"))
        XCTAssertNil(rig.model.preferredPhoneEntry)

        let refusedAgain = await rig.model.retryFailedStart()
        XCTAssertEqual(refusedAgain, .failed(.engineRefused))
        XCTAssertEqual(rig.model.playbackCommand?.isFailure, true, "the failure stays until something plays")

        rig.engine.refusesPlay = false
        let retried = await rig.model.retryFailedStart()
        XCTAssertEqual(retried, .resumed)
        XCTAssertEqual(rig.model.preferredPhoneEntry, id("a"))
        XCTAssertNil(rig.model.playbackCommand)
        XCTAssertTrue(rig.player.isPlaying)
        XCTAssertEqual(rig.engine.loads, 1, "Retry plays the loaded file; it is not loaded again")
    }

    func testTransportIntentRequiresTheEngineToAcceptPlay() async throws {
        let rig = try await makeRig()
        rig.engine.refusesPlay = true
        let refused = await rig.model.playCached(try rig.row("a"))
        XCTAssertEqual(refused, .failed(.engineRefused))
        XCTAssertNotNil(rig.player.item)
        rig.player.togglePlayPause()
        XCTAssertFalse(rig.player.isPlaying)
        XCTAssertNil(rig.model.preferredPhoneEntry)
        rig.engine.refusesPlay = false
        rig.player.togglePlayPause()
        XCTAssertTrue(rig.player.isPlaying)
        XCTAssertEqual(rig.model.preferredPhoneEntry, id("a"))
    }

    func testMissingAudioFailsWithItsOwnMessageAndLeavesThePlayerAlone() async throws {
        let rig = try await makeRig()
        try await rig.cache.remove(entryID: id("a"))
        let outcome = await rig.model.playCached(try rig.row("a"))
        XCTAssertEqual(outcome, .failed(.missingMedia))
        XCTAssertEqual(rig.model.playbackCommand?.text, "Audio missing. Download it before playing.")
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.engine.loads, 0)
    }

    func testStageTraceRequiresOptInAndKnownTokenAndRetainsNewestEventsInOrder() {
        let trace = LibraryPlaybackTrace()
        trace.record(.acknowledged, token: 1)
        XCTAssertTrue(trace.events().isEmpty)
        trace.isEnabled = true
        trace.record(.playCalled, token: 0)
        XCTAssertTrue(trace.events().isEmpty, "untraced starts cannot create a bogus token-zero sample")
        for token in 1...UInt64(LibraryPlaybackTrace.capacity + 7) {
            trace.record(.acknowledged, token: token)
        }
        let events = trace.events()
        XCTAssertEqual(events.count, LibraryPlaybackTrace.capacity)
        XCTAssertEqual(events.first?.token, 8)
        XCTAssertEqual(events.last?.token, UInt64(LibraryPlaybackTrace.capacity + 7))
        XCTAssertEqual(events.map(\.sequence), events.map(\.sequence).sorted())
        trace.reset()
        XCTAssertTrue(trace.events().isEmpty)
        trace.record(.acknowledged, token: 20)
        XCTAssertEqual(trace.events().first?.sequence, 1)
    }

    // TRACE 1.1: the held cached-admission fixture causes a measured wait, and
    // the trace names its acknowledgment/play-call limits without owner data.
    func testStageTraceMeasuresHeldAdmissionAndNamesAcknowledgmentAndPlayCallLimits() async throws {
        let sentinel = "private-trace-episode-sentinel"
        let rig = try await makeRig(firstID: sentinel)
        let row = try rig.row(sentinel)
        let trace = LibraryPlaybackTrace.shared
        trace.isEnabled = true
        trace.reset()
        defer { trace.isEnabled = false; trace.reset() }

        let start = try await heldStart(rig) { await rig.model.startCached(row, kind: .select) }
        XCTAssertEqual(rig.model.playbackCommand, .starting(entryID: row.id, title: row.title))
        await rig.cache.release()
        let outcome = await start.value
        XCTAssertEqual(outcome, .started)

        let token = rig.model.commandState.token
        let stages = trace.events().filter { $0.token == token }.map(\.stage)
        XCTAssertEqual(stages.first, .acknowledged, "\(stages)")
        XCTAssertTrue(stages.contains(.admissionBegan), "\(stages)")
        XCTAssertTrue(stages.contains(.admissionSettled), "\(stages)")
        XCTAssertTrue(stages.contains(.loadCalled), "\(stages)")
        XCTAssertTrue(stages.contains(.sessionActivated), "\(stages)")
        XCTAssertTrue(stages.contains(.playCalled), "\(stages)")
        XCTAssertEqual(stages.last, .settled, "\(stages)")

        let admission = try XCTUnwrap(trace.measuredWait(.acknowledgedToAdmissionSettled, token: token))
        XCTAssertGreaterThan(admission, 0, "the lookup was held mid-admission")
        XCTAssertNotNil(trace.measuredWait(.acknowledgedToPlayCalled, token: token))
        XCTAssertNotNil(trace.measuredWait(.loadCalledToPlayCalled, token: token))

        let report = trace.report()
        print(report)
        XCTAssertTrue(report.contains("acknowledged=dispatch-boundary"), report)
        XCTAssertTrue(report.contains("playCalled=call-boundary"), report)
        XCTAssertFalse(report.contains(row.title), report)
        XCTAssertFalse(report.contains(row.id.rawValue), report)
    }
}
