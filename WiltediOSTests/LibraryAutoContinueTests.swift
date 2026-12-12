import Combine
import CryptoKit
import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedPlayback
import XCTest
@testable import WiltediOS

/// Auto-continue: a finished episode is followed by the next one of the shared play order, on the
/// real model, player and file cache with an in-memory server standing in for the Mac.
@MainActor
final class LibraryAutoContinueTests: XCTestCase {
    private var scratch: URL!
    private var server = InMemoryLibraryServer(writerDeviceID: "mac")
    lazy var mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
    private let revision = try! RevisionID(rawValue: "rev-1")
    private let payload = Data((0..<2_000).map { UInt8($0 % 251) })
    private var versions: [LibraryRecordKey: UInt64] = [:]
    private var localSeq: UInt64 = 0

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("library-autocontinue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: scratch) }

    /// Starts the next case of a table-driven test from an empty fixture: a new server, Mac and scratch folder.
    func freshFixture() throws {
        try? FileManager.default.removeItem(at: scratch)
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("library-autocontinue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        server = InMemoryLibraryServer(writerDeviceID: "mac")
        mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
        versions = [:]
        localSeq = 0
    }

    struct Rig {
        let model: LibraryAppModel
        let player: LibraryPlayer
        let engine: AutoEngine
    }

    func id(_ raw: String) -> ItemID { try! ItemID(rawValue: raw) }

    private func macPush(_ changes: [LibraryChange]) async throws {
        let pending = changes.map { change -> PendingLibraryChange in
            localSeq += 1
            return PendingLibraryChange(localSeq: localSeq, change: change, baseVersion: versions[change.key] ?? 0)
        }
        let result = try await mac.push(changes: pending)
        XCTAssertTrue(result.failures.isEmpty)
        for ack in result.acknowledged { versions[ack.key] = ack.version }
    }

    /// Entries in the order given, published first to last, queued in the order given, all on the phone.
    /// `gate` wraps the media cache so a test can hold a cache lookup at a chosen moment.
    func makeRig(
        entries: [String] = ["a", "b", "c", "d"],
        queue: [String]? = nil, autoPlayNext: Bool = true, feedDuration: Double = 600,
        gate: LookupGate? = nil, feedByEntry: [String: String] = [:], showSpeeds: [String: Double] = [:]
    ) async throws -> Rig {
        let q = queue ?? entries
        let baseCache = FileMediaCache(rootURL: scratch.appendingPathComponent("cache"))
        let cache: any LibraryMediaCache = gate.map { AutoContinueGatedMediaCache(base: baseCache, gate: $0) } ?? baseCache
        let showForEntry = Dictionary(entries.map { ($0, feedByEntry[$0] ?? "show") }, uniquingKeysWith: { _, latest in latest })
        let showIDs = Set(showForEntry.values).sorted()
        var changes: [LibraryChange] = showIDs.map { raw in
            .source(LibrarySource(id: id(raw), kind: .podcastFeed, title: raw == "show" ? "The Show" : "The \(raw)"))
        }
        for (offset, raw) in entries.enumerated() {
            changes.append(.entry(try LibraryEntry(
                id: id(raw), kind: .podcastEpisode, sourceID: id(showForEntry[raw]!), title: "Title \(raw)", summary: "",
                publishedAt: Date(timeIntervalSince1970: 1_600_000_000 + Double(offset) * 86_400), durationSeconds: feedDuration,
                removal: .none, removedAt: nil)))

        }
        for (position, raw) in q.enumerated() { changes.append(.slot(try QueueSlot(entryID: id(raw), sortKey: Double(position)))) }
        try await macPush(changes)
        let phone = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner")
        let mirror = FileLibraryStore(url: scratch.appendingPathComponent("mirror-" + UUID().uuidString + ".json"))
        try await PreparedMediaFixture.bootstrap(mirror, transport: phone)
        if !showSpeeds.isEmpty {
            let projection = try Dictionary(uniqueKeysWithValues: showSpeeds.map { raw, speed in
                (raw, try LibraryShowPlaybackSpeed(feedID: id(raw), speed: speed, revision: 1))
            })
            try await mac.publishStats(LibraryStats(
                supportedIntentActions: ["setShowPlaybackSpeed"], showPlaybackSpeeds: projection))
        }
        for raw in entries {
            let file = scratch.appendingPathComponent(UUID().uuidString)
            try payload.write(to: file)
            _ = try await PreparedMediaFixture.adopt(into: cache,
                verifiedFile: file,
                for: PreparedMediaFixture.certified(LibraryMediaOffer(
                    entryID: id(raw), revisionID: revision,
                    contentHash: MediaHash.prefix + SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(),
                    byteCount: Int64(payload.count), mediaType: "audio/mp4", durationSeconds: 600)), owner: "fixture-owner")
        }
        let engine = AutoEngine()
        let player = LibraryPlayer(
            engine: engine, session: AutoSession(), nowPlaying: AutoNowPlaying(), remoteCommands: AutoRemote(),
            sessionEvents: AutoEvents(), tickInterval: .seconds(3600))
        player.apply(LibraryPlaybackPreferences(
            defaultSpeed: 1.25, skipBackSeconds: 15, skipForwardSeconds: 30, autoPlayNext: autoPlayNext))
        let model = LibraryAppModel(
            transport: phone, store: mirror, deviceID: "phone", mediaCache: cache,
            handoffTiming: LibraryHandoffTiming(
                observeInterval: SyncCadence.phoneObserveInterval, sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
                settleSleep: { _ in }),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, timeZone: TimeZone(identifier: "UTC")!)
        model.attachPlayer(player)
        await model.refresh()
        for raw in entries { model.media[id(raw)] = .onPhone }
        return Rig(model: model, player: player, engine: engine)
    }

    func inProgressOnMac(_ raw: String, position: Double = 100, at seconds: TimeInterval = 1_650_000_000) async throws {
        await server.setClock(Date(timeIntervalSince1970: seconds))
        let record = try DevicePlaybackPosition(
            deviceID: "mac", entryID: id(raw), revision: revision, positionSeconds: position, rate: 1, isPlaying: false, epoch: 1,
            publishedAt: Date(timeIntervalSince1970: seconds))
        try await mac.publish(record, as: .progress)
    }

    func complete(_ raw: String, at seconds: TimeInterval) async throws {
        try await macPush([.listening(ListeningRecord(
            itemID: id(raw), completedAt: Date(timeIntervalSince1970: seconds), updatedAt: Date(timeIntervalSince1970: seconds),
            deviceID: "mac"))])
    }

    func start(_ rig: Rig, _ raw: String) async {
        let row = try! XCTUnwrap(rig.model.queued.first { $0.id == id(raw) })
        await rig.model.playCached(row)
    }

    func eventually(_ what: String, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            if ContinuousClock.now >= deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func settle() async { await settleOnClock() }

    /// One fixture, four views of the order: the phone's list, CarPlay's list, Siri's list and what
    /// auto-continue plays, which must all be the same sequence.
    func testPhoneListCarPlaySiriAndAutoContinueAgree() async throws {
        let rig = try await makeRig()
        try await inProgressOnMac("c")
        try await complete("b", at: 1_690_000_000)
        await rig.model.refresh()
        for raw in ["a", "b", "c", "d"] { rig.model.media[id(raw)] = .onPhone }
        let phone = rig.model.visibleRows.map(\.id.rawValue)
        XCTAssertEqual(phone, ["c", "a", "d", "b"], "in progress, oldest not-started, completed last")
        let car = CarEpisodeList.make(model: rig.model, playingID: nil)
        guard case let .episodes(carRows) = car.content else { return XCTFail("no car list") }
        XCTAssertEqual(carRows.map(\.id.rawValue), phone)
        let macPosition = try XCTUnwrap(rig.model.progress[id("c")], "the Mac's position reaches the phone row")
        XCTAssertEqual(macPosition.positionSeconds, 100)
        XCTAssertNotNil(CarEpisodeList.fraction(macPosition, duration: try XCTUnwrap(rig.model.queued.first { $0.id == id("c") }?.durationSeconds)))
        XCTAssertEqual(
            carRows.first?.detail.components(separatedBy: " · ").last,
            "08:20 left",
            "the car row reads the time left")
        let phoneDate = carRows[0].row.publishedAt.formatted(.dateTime.month(.abbreviated).day().year())
        XCTAssertEqual(carRows[0].row.showAndDurationText(), "The Show - 10:00", "the phone row retains feed and total duration")
        XCTAssertEqual(carRows[0].row.publicationDateText, phoneDate, "and the date, on its own line")
        let siri = await LibraryVoiceTarget(model: rig.model, player: rig.player).voiceSnapshot()
        XCTAssertEqual(siri.downloaded.map(\.id.rawValue), phone)
        await start(rig, "c")
        var played = ["c"]
        for _ in 0..<5 {
            let current = try XCTUnwrap(rig.player.item?.entryID)
            rig.engine.finishNaturally()
            await settle()
            guard let next = rig.player.item?.entryID, next != current else { break }
            played.append(next.rawValue)
        }
        XCTAssertEqual(played, phone.filter { $0 != "b" }, "auto-continue walks the list, skipping the completed one")
    }

    func testAFinishedEpisodeIsFollowedByTheNextOneAtTheListenersSpeed() async throws {
        let rig = try await makeRig()
        await start(rig, "a")
        rig.player.setRate(1.5)
        rig.engine.finishNaturally()
        try await eventually("the next episode at the listener's speed") {
            rig.player.item?.entryID == self.id("b") && rig.player.isPlaying && rig.player.rate == 1.5
        }
        XCTAssertEqual(rig.player.rate, 1.5, "the speed the listener chose carries over")
    }

    func testAutomaticAdvanceAcrossShowsUsesTheDestinationShowsSpeed() async throws {
        let cases: [(label: String, speeds: [String: Double], expected: Double)] = [
            ("destination show's saved speed", ["show-a": 1.5, "show-b": 1.75], 1.75),
            ("phone default, no rate leak from the source show", ["show-a": 1.75], 1.25),
        ]
        for testCase in cases {
            do {
                try freshFixture()
                let rig = try await makeRig(
                    entries: ["a", "b"], feedByEntry: ["a": "show-a", "b": "show-b"], showSpeeds: testCase.speeds)
                await start(rig, "a")
                rig.player.setRate(2.0)
                rig.engine.finishNaturally()
                try await eventually("[\(testCase.label)] show B to start at \(testCase.expected)") {
                    rig.player.item?.entryID == self.id("b") && rig.player.isPlaying && rig.player.rate == testCase.expected
                }
            } catch {
                XCTFail("[\(testCase.label)] \(error)")
            }
        }
    }

    func testTheCapturedForwardSuffixDecidesWhatPlaysNextAndItStopsWhenNoneRemain() async throws {
        let cases: [(label: String, entries: [String], inProgress: String, position: Double,
                     listed: [String], start: String, played: [String])] = [
            ("captured suffix minus the start", ["a", "b", "c", "d"], "c", 100, ["c", "a", "b", "d"], "b", ["b", "d"]),
            ("middle episode, earlier unfinished one not restarted", ["18", "19", "20", "21"], "18", 50,
             ["18", "19", "20", "21"], "19", ["19", "20", "21"]),
        ]
        for testCase in cases {
            let label = testCase.label
            do {
                try freshFixture()
                let rig = try await makeRig(entries: testCase.entries)
                try await inProgressOnMac(testCase.inProgress, position: testCase.position)
                await rig.model.refresh()
                for raw in testCase.entries { rig.model.media[id(raw)] = .onPhone }
                let listed = rig.model.playOrderRows.map(\.id.rawValue)
                XCTAssertEqual(listed, testCase.listed, "[\(label)] in progress first, then oldest published first")
                await start(rig, testCase.start)
                var played = [testCase.start]
                for _ in 0..<5 {
                    let current = try XCTUnwrap(rig.player.item?.entryID)
                    rig.engine.finishNaturally()
                    await settle()
                    guard let next = rig.player.item?.entryID, next != current else { break }
                    played.append(next.rawValue)
                }
                XCTAssertEqual(played, testCase.played,
                               "[\(label)] the chain follows the forward suffix, minus the one started with, and never restarts an earlier unfinished episode")
                XCTAssertEqual(rig.player.status, .ended, "[\(label)] after the last one, playback stops cleanly")
                XCTAssertEqual(rig.player.item?.entryID, id(testCase.played.last!), "[\(label)]")
            } catch {
                XCTFail("[\(label)] \(error)")
            }
        }
    }

    func testCompletedEpisodesAreSkippedAndListedLastMostRecentFirst() async throws {
        let rig = try await makeRig()
        try await complete("b", at: 1_690_000_000)
        try await complete("a", at: 1_695_000_000)
        await rig.model.refresh()
        for raw in ["a", "b", "c", "d"] { rig.model.media[id(raw)] = .onPhone }
        XCTAssertEqual(rig.model.playOrderRows.map(\.id.rawValue), ["c", "d", "a", "b"])
        await start(rig, "c")
        rig.engine.finishNaturally()
        try await eventually("d after c") { rig.player.item?.entryID == self.id("d") }
        rig.engine.finishNaturally()
        await settle()
        XCTAssertEqual(rig.player.item?.entryID, id("d"), "only completed episodes are left, so it stops")
        XCTAssertEqual(rig.player.status, .ended)
    }

    func testAnEpisodePlayedToItsEndEarlierIsNotPickedUpAgain() async throws {
        let rig = try await makeRig()
        let next = id("c")
        let changes = rig.model.$finished.sink { finished in
            XCTAssertNil(finished[next], "The new episode must never inherit the previous episode's end")
        }
        defer { changes.cancel() }
        await start(rig, "a")
        rig.engine.finishNaturally()
        try await eventually("b") { rig.player.item?.entryID == self.id("b") }
        rig.engine.finishNaturally()
        try await eventually("c") { rig.player.item?.entryID == self.id("c") }
        XCTAssertNotNil(rig.model.finished[id("a")], "an episode played out counts as completed for ordering")
        XCTAssertEqual(rig.model.playOrderRows.map(\.id.rawValue).suffix(2).sorted(), ["a", "b"])
    }

    func testPlayingAnEpisodeToItsEndSendsTheMacOneMarkCompleted() async throws {
        let rig = try await makeRig(autoPlayNext: false)
        await start(rig, "a")
        rig.engine.finishNaturally()
        try await eventually("the intent") { rig.model.decisions.contains { $0.entryID == self.id("a") && $0.isSilent } }
        let sent = try await mac.listIntents()
        XCTAssertEqual(sent.map(\.action), [.markDone(entryID: id("a"))], "the Mac is told, not left to guess from a position")
        XCTAssertEqual(sent.first?.deviceID, "phone")
        XCTAssertNotNil(rig.model.queued.first { $0.id == id("a") }, "the row stays until the Mac takes it off the Larder")
        XCTAssertNil(rig.model.decisionStatus(for: id("a")), "and says nothing about a request the listener did not make")
        // Starting it again and letting it finish again does not stack a second request.
        await start(rig, "a")
        rig.engine.finishNaturally()
        await settle()
        let again = try await mac.listIntents()
        XCTAssertEqual(again.count, 1)
        let row = try XCTUnwrap(rig.model.queued.first { $0.id == id("a") })
        XCTAssertTrue(rig.model.decisionActions(for: row).contains(.markDone), "the row's own buttons stay while the Mac has not answered")
        await rig.model.decide(.markDone, entryID: id("a"))
        XCTAssertNotNil(rig.model.pendingDecision(for: id("a")), "the listener's own decision is not blocked by the silent one")
    }

    func testManualRemoveStopsImmediatelyAndKeepsRealPositionInsteadOfSynthesizingEOF() async throws {
        let rig = try await makeRig(autoPlayNext: false)
        await start(rig, "a")
        rig.player.seek(to: 123)
        rig.player.setRate(1.5)
        rig.player.refreshPosition()
        XCTAssertEqual(rig.player.position, 123, "The actual loaded playhead is established before withdrawal")
        XCTAssertEqual(rig.engine.currentTime, 123)
        await rig.model.decide(.removeFromLarder, entryID: id("a"))
        XCTAssertNil(rig.player.item)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(rig.model.handoffState.lastPosition, 123,
                       "Unloading must preserve the raw paused playhead for handoff")
        XCTAssertEqual(rig.player.rate, 1.5)
        rig.engine.finishNaturally() // a late engine callback cannot invent EOF after withdrawal
        await settle()
        let sent = try await mac.listIntents().map(\.action)
        XCTAssertTrue(sent.contains(.removeFromLarder(entryID: id("a"))))
        XCTAssertFalse(sent.contains(.markDone(entryID: id("a"))), "Manual Remove owns the finish; a stopped callback is not natural EOF")
        XCTAssertNil(rig.model.playedOut[id("a")])
        await rig.model.waitForHandoff()
        XCTAssertEqual(rig.model.handoffState.lastPosition, 123,
                       "Settled handoff must not replace the departed playhead with unloaded zero")
        XCTAssertEqual(rig.model.handoffState.ownPositions[id("a")]?.record.positionSeconds, 123)
        XCTAssertFalse(rig.model.decisions.contains { $0.isSilent && $0.entryID == id("a") })
    }

    func testAnEpisodeTheMacAlreadyCompletedSendsNothingWhenItPlaysOut() async throws {
        let rig = try await makeRig(autoPlayNext: false)
        try await complete("a", at: 1_690_000_000)
        await rig.model.refresh()
        await start(rig, "a")
        rig.engine.finishNaturally()
        await settle()
        let sent = try await mac.listIntents()
        XCTAssertTrue(sent.isEmpty)
    }

    func testTheSettingOffLeavesTheEpisodeEnded() async throws {
        let rig = try await makeRig(autoPlayNext: false)
        await start(rig, "a")
        rig.engine.finishNaturally()
        await settle()
        XCTAssertEqual(rig.player.item?.entryID, id("a"))
        XCTAssertEqual(rig.player.status, .ended)
    }

    /// The feed says 900 s, the file is 600 s: a position at the file's end is not at the feed's end.
    func testAFeedLengthThatDiffersFromTheFilesDoesNotBringBackAFinishedEpisode() async throws {
        let rig = try await makeRig(feedDuration: 900)
        await start(rig, "a")
        var played = ["a"]
        for _ in 0..<6 {
            let current = try XCTUnwrap(rig.player.item?.entryID)
            rig.engine.finishNaturally()
            await settle()
            guard let next = rig.player.item?.entryID, next != current else { break }
            played.append(next.rawValue)
        }
        XCTAssertEqual(played, ["a", "b", "c", "d"], "no episode comes round twice")
    }

    func testTheEndedEpisodesFinalPositionIsKeptEvenThoughThePlayerMovedOn() async throws {
        let rig = try await makeRig()
        await start(rig, "a")
        rig.engine.finishNaturally()
        try await eventually("b") { rig.player.item?.entryID == self.id("b") }
        XCTAssertEqual(rig.model.handoffState.ownPositions[id("a")]?.record.positionSeconds, 600)
    }

    func testPlayingAnEndedEpisodeAgainTakesItOutOfCompletedAndPutsItFirst() async throws {
        let rig = try await makeRig()
        await start(rig, "a")
        rig.engine.finishNaturally()
        try await eventually("b") { rig.player.item?.entryID == self.id("b") }
        XCTAssertNotNil(rig.model.finished[id("a")])
        await start(rig, "a")
        try await eventually("a no longer finished") { rig.model.finished[self.id("a")] == nil }
        rig.player.seek(to: 30)
        try await eventually("a leads the list") { rig.model.playOrderRows.first?.id == self.id("a") }
    }

    func testAPauseAfterTheEndAndBeforeTheLookupCancelsTheContinuation() async throws {
        let rig = try await makeRig()
        await start(rig, "a")
        rig.engine.finishNaturally()
        rig.player.pause()   // commanded before the continuation has run
        await settle()
        XCTAssertEqual(rig.player.item?.entryID, id("a"))
    }

    func testASpeedChosenByAnotherStartIsNotOverwritten() async throws {
        let rig = try await makeRig()
        await start(rig, "a")
        rig.player.setRate(1.5)
        rig.engine.finishNaturally()
        await start(rig, "b")   // another start, same target as the continuation, at the default speed
        rig.player.setRate(1.0)
        await settle()
        XCTAssertEqual(rig.player.item?.entryID, id("b"))
        XCTAssertEqual(rig.player.rate, 1.0)
    }

    func testAPauseNearTheEndNeverAdvances() async throws {
        let rig = try await makeRig()
        await start(rig, "a")
        rig.player.seek(to: 595)
        rig.player.pause()
        rig.engine.finishNaturally()
        await settle()
        XCTAssertEqual(rig.player.item?.entryID, id("a"))
        XCTAssertEqual(rig.player.status, .paused)
    }

    func testAStaleLoadsFinishNeverAdvances() async throws {
        let rig = try await makeRig()
        await start(rig, "a")
        await start(rig, "b")
        rig.engine.finishNaturally(reporting: 1)
        await settle()
        XCTAssertEqual(rig.player.item?.entryID, id("b"))
        XCTAssertEqual(rig.player.status, .playing)
    }

    func testTheSettingDefaultsOnPersistsAndReachesThePlayer() {
        let suite = "autoplay-settings-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = LibrarySettingsStore(defaults: defaults)
        XCTAssertTrue(store.autoPlayNext)
        XCTAssertTrue(store.playback.autoPlayNext)
        store.autoPlayNext = false
        XCTAssertFalse(LibrarySettingsStore(defaults: defaults).autoPlayNext)
        XCTAssertFalse(store.playback.autoPlayNext)
        defaults.removePersistentDomain(forName: suite)
    }

    /// A continuation still in its candidate's start lookup is superseded by the listener's command:
    /// it never starts its candidate over a reselected episode, and never resumes a paused one.
    func testASupersededContinuationNeverStartsOverAReselectedItem() async throws {
        let rig = try await continuationHeldInItsStartLookup()
        let pick = Task { await self.start(rig, "21") }   // the listener reselects meanwhile
        try await eventually("the pick to own playback") { rig.model.playbackCommand?.entryID == self.id("21") }
        try await finishHeldContinuation(rig)
        await pick.value
        XCTAssertEqual(rig.player.item?.entryID, id("21"), "the superseded continuation never started 20")
        rig.player.pause()
        await settle()
        XCTAssertEqual(rig.player.item?.entryID, id("21"))
        XCTAssertEqual(rig.player.status, .paused, "nothing resumes the reselected episode after its pause")
    }

    func testASupersededContinuationNeverResumesAfterAPause() async throws {
        let rig = try await continuationHeldInItsStartLookup()
        rig.player.pause()   // the lock screen, while candidate 20's file is looked up
        try await finishHeldContinuation(rig)
        XCTAssertEqual(rig.player.item?.entryID, id("19"))
        XCTAssertEqual(rig.player.status, .ended, "the paused, finished episode stays where it was")
    }

    private var heldAdvance: Task<Void, Never>?
    private var heldGate: LookupGate?

    /// 19 played out; the continuation's start for 20 is pending inside its own cache lookup.
    private func continuationHeldInItsStartLookup() async throws -> Rig {
        let gate = LookupGate()
        let rig = try await makeRig(entries: ["19", "20", "21"], autoPlayNext: false, gate: gate)
        await start(rig, "19")
        rig.engine.finishNaturally()
        try await eventually("the completion") {
            rig.model.decisions.contains { $0.isSilent && $0.entryID == self.id("19") }
        }
        await rig.model.waitForHandoff()
        await settle()
        await gate.arm()
        heldAdvance = Task { await rig.model.autoContinue(after: self.id("19")) }
        heldGate = gate
        try await gate.waitForHold()   // the candidate snapshot
        await gate.releaseNext()
        try await eventually("20's start to be pending") { rig.model.playbackCommand?.entryID == self.id("20") }
        return rig
    }

    private func finishHeldContinuation(_ rig: Rig) async throws {
        await heldGate?.disarm()
        await heldAdvance?.value
        await settle()
    }
}
