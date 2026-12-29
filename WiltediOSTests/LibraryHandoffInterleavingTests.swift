import Foundation
import SwiftUI
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
extension LibraryHandoffModelTests {
    func testSeededHandoffInterleavingsPreservePhoneRewindAndAcceptFreshMacTakeover() async throws {
        let offline = OfflineSwitchTransport.Switch()
        let transport = OfflineSwitchTransport(inner: phoneTransport, offlineSwitch: offline)
        let mirrorURL = scratch.appendingPathComponent("seeded-handoff-mirror.json")
        let ownPositionsURL = scratch.appendingPathComponent("seeded-handoff-positions.json")
        var rig = try await makeRig(
            cached: rev1, transport: transport, ownPositionsURL: ownPositionsURL, mirrorURL: mirrorURL)
        try await macStoredPosition(98, epoch: 0)
        await rig.model.refresh()

        var expectedPosition = 98.0
        let schedules: [(seed: Int, takeOffline: Bool, relaunchBeforeSync: Bool, acceptMacTakeover: Bool)] = [
            (17, true, true, false),
            (29, false, false, false),
            (43, true, true, true),
        ]

        for schedule in schedules {
            offline.offline = false
            rig.player.start(try await item(rig), at: expectedPosition)
            await rig.model.waitForHandoff()

            await setTime(clock.now.timeIntervalSince1970 + Double(schedule.seed))
            let nextPosition = schedule.seed == 17 ? 8.4 : expectedPosition + Double(schedule.seed)
            rig.engine.currentTime = nextPosition
            rig.player.seek(to: nextPosition)
            await rig.model.waitForHandoff()
            if schedule.takeOffline { offline.offline = true }
            rig.player.pause()
            await rig.model.waitForHandoff()
            XCTAssertEqual(rig.model.resumeStart(for: entryID, cachedRevision: rev1), nextPosition)

            // A delayed Mac record can carry a later timestamp but an older session epoch.
            try await macPublishes(
                epoch: 0, playing: false, position: 98,
                at: clock.now.timeIntervalSince1970 + 30)
            if schedule.relaunchBeforeSync {
                rig = try await makeRig(
                    cached: rev1, transport: transport, ownPositionsURL: ownPositionsURL,
                    mirrorURL: mirrorURL, seedLibrary: false, bootstrap: false, refresh: false)
            }

            offline.offline = false
            await rig.model.refresh()
            XCTAssertEqual(
                rig.model.resumeStart(for: entryID, cachedRevision: rev1), nextPosition,
                "seed=\(schedule.seed) stale Mac state must preserve the phone's explicit position")

            if !schedule.relaunchBeforeSync {
                rig = try await makeRig(
                    cached: rev1, transport: transport, ownPositionsURL: ownPositionsURL,
                    mirrorURL: mirrorURL, seedLibrary: false, bootstrap: false, refresh: false)
                XCTAssertEqual(rig.model.resumeStart(for: entryID, cachedRevision: rev1), nextPosition)
            }

            if schedule.acceptMacTakeover {
                let macPosition = nextPosition + 120
                try await macPublishes(
                    epoch: 100, playing: false, position: macPosition,
                    at: clock.now.timeIntervalSince1970 + 30)
                await rig.model.refresh()
                XCTAssertEqual(rig.model.resumeStart(for: entryID, cachedRevision: rev1), macPosition)
                await rig.model.playCached(try row())
                await rig.model.waitForHandoff()
                XCTAssertEqual(rig.player.position, macPosition, "a fresh higher-epoch Mac takeover is honored")
                expectedPosition = macPosition
            } else {
                expectedPosition = nextPosition
            }
        }
    }

    func testStaleMacRewindAfterColdRelaunchPreservesPhone98SecondResume() async throws {
        let ownPositionsURL = scratch.appendingPathComponent("phone-positions.json")
        let mirrorURL = scratch.appendingPathComponent("phone-library.json")
        var rig = try await makeRig(
            cached: rev1, ownPositionsURL: ownPositionsURL, mirrorURL: mirrorURL)

        rig.player.start(try await item(rig), at: 98)
        await rig.model.waitForHandoff()
        rig.player.pause()
        await rig.model.waitForHandoff()
        let paused = try await phoneRecord()
        XCTAssertEqual(paused.positionSeconds, 98)

        // The delayed Mac record is older by session epoch, even though its wall clock is later.
        try await macPublishes(epoch: 0, playing: false, position: 8.4,
                               at: clock.now.timeIntervalSince1970 + 30)
        rig = try await makeRig(
            cached: rev1, ownPositionsURL: ownPositionsURL, mirrorURL: mirrorURL,
            seedLibrary: false, bootstrap: false, refresh: false)
        await rig.model.refresh()
        XCTAssertEqual(rig.model.resumeStart(for: entryID, cachedRevision: rev1), 98)

        // A real row launch resumes from the durable phone checkpoint without seeking backward.
        await rig.model.playCached(try row())
        await rig.model.waitForHandoff()
        XCTAssertEqual(rig.player.position, 98)
        let resumed = try await phoneRecord()
        XCTAssertEqual(resumed.positionSeconds, 98)
    }
}


@MainActor
extension LibraryHandoffModelTests {

    func phoneProgress() async throws -> DevicePlaybackPosition? {
        try await mac.fetchDeviceRecords().progress.first { $0.record.deviceID == "phone" }?.record
    }

    func testAPauseThatCouldNotBePublishedIsRepublishedOnTheNextSync() async throws {
        let offline = OfflineSwitchTransport.Switch()
        let rig = try await makeRig(cached: rev1, transport: OfflineSwitchTransport(inner: phoneTransport, offlineSwitch: offline))
        rig.player.start(try await item(rig), at: 10)
        await rig.model.waitForHandoff()
        offline.offline = true
        await setTime(1_030)
        rig.engine.currentTime = 300
        rig.player.seek(to: 300)
        await rig.model.waitForHandoff()
        rig.player.pause()
        await rig.model.waitForHandoff()
        let stale = try await phoneRecord()
        XCTAssertTrue(stale.isPlaying, "the pause never reached the server")
        XCTAssertLessThan(stale.positionSeconds, 300)

        offline.offline = false
        await setTime(1_040)
        await rig.model.refresh()

        let progress = try await phoneProgress()
        XCTAssertEqual(progress?.isPlaying, false)
        XCTAssertEqual(progress?.positionSeconds, 300)
        XCTAssertEqual(progress?.revision, rev1)
        XCTAssertEqual(rig.model.resumeStart(for: entryID, cachedRevision: rev1), 300)
    }

    func testAListenWithNoSessionAtAllIsPublishedOnceBackOnline() async throws {
        let offline = OfflineSwitchTransport.Switch()
        offline.offline = true
        let rig = try await makeRig(cached: rev1, transport: OfflineSwitchTransport(inner: phoneTransport, offlineSwitch: offline))
        rig.player.start(try await item(rig), at: 30)
        await rig.model.waitForHandoff()
        await setTime(1_060)
        rig.engine.currentTime = 200
        rig.player.refreshPosition()
        await rig.model.waitForHandoff()
        rig.player.pause()
        await rig.model.waitForHandoff()
        let nothing = try await phoneProgress()
        XCTAssertNil(nothing, "takeover failed offline, so nothing was published")

        offline.offline = false
        await setTime(1_070)
        await rig.model.refresh()

        let progress = try await phoneProgress()
        XCTAssertEqual(progress?.positionSeconds, 200)
        XCTAssertEqual(progress?.isPlaying, false)
        XCTAssertEqual(progress?.revision, rev1)
        XCTAssertEqual(rig.model.resumeStart(for: entryID, cachedRevision: rev1), 200)
    }

    func testAnOfflineListenAfterAMacTakeoverIsPublishedAtTheMacsEpochSoTheMacAdoptsIt() async throws {
        let offline = OfflineSwitchTransport.Switch()
        let rig = try await makeRig(cached: rev1, transport: OfflineSwitchTransport(inner: phoneTransport, offlineSwitch: offline))
        rig.player.start(try await item(rig), at: 10)   // the phone's session, epoch 1
        await rig.model.waitForHandoff()
        rig.player.pause()
        await rig.model.waitForHandoff()
        try await macPublishes(epoch: 2, playing: false, position: 600, at: 1_020)
        await rig.model.refresh()

        offline.offline = true
        await setTime(1_030)
        rig.player.start(try await item(rig), at: 700)
        await rig.model.waitForHandoff()
        await setTime(1_060)
        rig.engine.currentTime = 900
        rig.player.refreshPosition()
        await rig.model.waitForHandoff()
        rig.player.pause()
        await rig.model.waitForHandoff()

        XCTAssertEqual(rig.model.resumeStart(for: entryID, cachedRevision: rev1), 900, "offline, the phone's newer listen beats the Mac's older record")

        offline.offline = false
        await setTime(1_070)
        await rig.model.refresh()

        let progress = try await phoneProgress()
        XCTAssertEqual(progress?.positionSeconds, 900)
        XCTAssertGreaterThanOrEqual(progress?.epoch ?? 0, 2, "published at the entry's highest epoch")
        let records = try await mac.fetchDeviceRecords()
        let candidates = HandoffPositionImport.candidates(records: records, localDeviceID: "mac")
        XCTAssertEqual(candidates.map(\.positionSeconds), [900], "the Mac would adopt the phone's listen")
        XCTAssertEqual(rig.model.resumeStart(for: entryID, cachedRevision: rev1), 900)
    }

    func testAnOfflineListenAfterAnEarlierStopIsStillPublished() async throws {
        let offline = OfflineSwitchTransport.Switch()
        let rig = try await makeRig(cached: rev1, transport: OfflineSwitchTransport(inner: phoneTransport, offlineSwitch: offline))
        rig.player.start(try await item(rig), at: 10)
        await rig.model.waitForHandoff()
        rig.player.stop()   // the session ends with the item gone
        await rig.model.waitForHandoff()

        offline.offline = true
        await setTime(1_030)
        rig.player.start(try await item(rig), at: 300)
        await rig.model.waitForHandoff()
        await setTime(1_060)
        rig.engine.currentTime = 450
        rig.player.refreshPosition()
        await rig.model.waitForHandoff()
        rig.player.pause()
        await rig.model.waitForHandoff()

        offline.offline = false
        await setTime(1_070)
        await rig.model.refresh()

        let progress = try await phoneProgress()
        XCTAssertEqual(progress?.positionSeconds, 450)
        XCTAssertEqual(progress?.isPlaying, false)
    }

    func testAPublishedPauseIsNotRepublishedAndProgressStaysAtThePause() async throws {
        let rig = try await makeRig(cached: rev1)
        rig.player.start(try await item(rig), at: 10)
        await rig.model.waitForHandoff()
        await setTime(1_030)
        rig.engine.currentTime = 400
        rig.player.seek(to: 400)
        await rig.model.waitForHandoff()
        rig.player.pause()
        await rig.model.waitForHandoff()
        let before = try await mac.fetchDeviceRecords().progress.first { $0.record.deviceID == "phone" }

        await setTime(1_100)
        await rig.model.refresh()

        let after = try await mac.fetchDeviceRecords().progress.first { $0.record.deviceID == "phone" }
        XCTAssertEqual(after?.serverModifiedAt, before?.serverModifiedAt, "nothing pending, nothing written")
        XCTAssertEqual(after?.record.positionSeconds, 400)
    }

    private func seedSecondEpisode(_ rig: Rig) async throws -> ItemID {
        let idB = try ItemID(rawValue: "item-b")
        let entryB = try LibraryEntry.podcastEpisode(
            id: idB, sourceID: idB, title: "Seaside walk", summary: "",
            publishedAt: Date(timeIntervalSince1970: 0), durationSeconds: 3_600,
            payload: PodcastEpisodePayload(enclosureURL: XCTUnwrap(URL(string: "https://example.test/episode.mp3")),
                                           episodeLink: XCTUnwrap(URL(string: "https://example.test/episode"))))
        let result = try await mac.push(changes: [
            PendingLibraryChange(localSeq: 3, change: .entry(entryB), baseVersion: 0),
            PendingLibraryChange(localSeq: 4, change: .slot(try QueueSlot(entryID: idB, sortKey: 1)), baseVersion: 0),
        ])
        XCTAssertTrue(result.failures.isEmpty)
        let fileB = scratch.appendingPathComponent("b")
        try payload.write(to: fileB)
        let offerB = try PreparedMediaFixture.certified(LibraryMediaOffer(
            entryID: idB, revisionID: rev1, contentHash: hash(payload), byteCount: Int64(payload.count),
            mediaType: "audio/mp4", durationSeconds: 3_600))
        _ = try await PreparedMediaFixture.adopt(into: rig.cache, verifiedFile: fileB, for: offerB, owner: "fixture-owner")
        await rig.model.refresh()
        rig.model.media[idB] = .onPhone
        XCTAssertNotNil(rig.model.logicalRow(for: idB))
        return idB
    }

    func testUncachedMacOfferDoesNotReappearWhenTheNewPhoneSelectionPauses() async throws {
        let rig = try await makeRig()
        let other = try await seedSecondEpisode(rig)
        try await macPublishes(epoch: 1, playing: false, position: 240, at: 1_000)
        await rig.model.refresh()
        let old = try XCTUnwrap(rig.model.continuation)
        XCTAssertEqual(old, .needsAudio(entryID: entryID, revision: rev1, source: old.source))
        XCTAssertNil(rig.model.continuationRequest)
        await rig.model.playCachedWithoutToggling(try XCTUnwrap(rig.model.logicalRow(for: other)))
        XCTAssertNil(rig.model.continuation)
        XCTAssertTrue(rig.player.isPlaying)
        rig.player.pause()
        await rig.model.waitForHandoff()
        await rig.model.updateContinuation(from: .init(nowPlaying: [old.source]))
        XCTAssertNil(rig.model.continuation)
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .local(other))
        XCTAssertTrue(rig.model.waitingRows(excluding: other).isEmpty)
        let intents = try await mac.listIntents()
        XCTAssertTrue(intents.isEmpty)
    }

    func testPlainOfferCannotRetakeTheSlotAfterAnExplicitPhoneChoice() async throws {
        // Both entries must have verified media to appear as waiting rows.
        let rig = try await makeRig(cached: rev1)
        let other = try await seedSecondEpisode(rig)
        try await macPublishes(epoch: 1, playing: false, position: 240, at: 1_000)
        await rig.model.refresh()
        let old = try XCTUnwrap(rig.model.continuation)
        XCTAssertEqual(rig.model.waitingRows(excluding: entryID).map(\.id), [other])
        XCTAssertNil(rig.model.continuationRequest)
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .offer(entryID))
        let row = try XCTUnwrap(rig.model.logicalRow(for: other))
        await rig.model.playCached(row)
        XCTAssertTrue(rig.player.isPlaying)
        XCTAssertNil(rig.model.continuation)
        rig.player.pause()
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .local(other))
        await rig.model.waitForHandoff()
        let repeated = LibraryDeviceRecords(nowPlaying: [old.source])
        await rig.model.updateContinuation(from: repeated)
        XCTAssertNil(rig.model.continuation)
        XCTAssertEqual(rig.model.waitingRows(excluding: other).map(\.id), [entryID])
        try await macPublishes(epoch: 10, playing: false, position: 285, at: 1_025)
        let latest = try await mac.fetchDeviceRecords()
        await rig.model.updateContinuation(from: latest)
        XCTAssertEqual(rig.model.continuation?.source.record.positionSeconds, 285)
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .local(other))
        XCTAssertEqual(rig.player.item?.entryID, other)
        XCTAssertFalse(rig.player.isPlaying)
        rig.model.resetListeningChoice()
        XCTAssertNil(rig.model.preferredPhoneEntry)
        XCTAssertNil(rig.model.handoffState.supersededOffer)
        XCTAssertNil(rig.model.continuation)
    }

    func testNewAndNotebookPlayOutrankOnlyTheMacOfferAlreadySeen() async throws {
        let rig = try await makeRig()
        let local = try await seedSecondEpisode(rig)
        let cached = await rig.cache.cachedEntries()
        let audio = try XCTUnwrap(cached[local])
        let paused = LibraryPlayer.Item(entryID: local, title: "Seaside walk", showTitle: "Field notes", fileURL: audio.url)
        await HostedAccessibility.prepare()
        let suite = "transport-intent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let selection = HandoffTabs.Selection()
        let view = HandoffTabs(selection: selection, rig: rig, settings: LibrarySettingsStore(defaults: defaults))
        let host = HostedView(view, size: CGSize(width: 320, height: 568), dark: true)
        func tap(_ identifier: String) throws {
            let button = try XCTUnwrap(host.element(identifier), identifier)
            XCTAssertTrue(host.window.bounds.contains(button.frame), "\(identifier) \(button.frame)")
            XCTAssertTrue(button.activate(), identifier)
            host.settle()
        }
        // Use the runtime's asynchronous verification path on the loaded file.
        rig.player.authorizePlayback = { [weak model = rig.model] item in
            guard let model else { return false }
            let token = model.beginExternalStart()
            let cached = await model.verifiedCachedMedia(item.entryID, token: token)
            return cached?.url == item.fileURL
        }
        for (index, route) in ["new", "notebook"].enumerated() {
            rig.model.resetListeningChoice()
            XCTAssertTrue(rig.player.start(paused, at: 42, autoplay: false))
            await rig.model.waitForHandoff()
            let epoch = 1 + index * 20
            let now = 1_000.0 + Double(index) * 60
            try await macPublishes(epoch: epoch, playing: false, position: 240, at: now)
            await rig.model.refresh()
            rig.model.deviceLinked = true
            let old = try XCTUnwrap(rig.model.continuation)
            XCTAssertNil(rig.model.continuationRequest)
            XCTAssertNil(rig.model.preferredPhoneEntry)
            XCTAssertNil(rig.model.handoffState.supersededOffer)
            XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .offer(entryID))
            selection.destination = route
            try await retainPhoneMount(host, "transport-\(route)-paused-320", labels: ["Seaside walk"])
            try tap("wilted-player-mini-toggle")
            try await eventually("admitted local Play from \(route)") { rig.player.isPlaying }
            XCTAssertEqual(rig.model.preferredPhoneEntry, local)
            XCTAssertEqual(rig.model.handoffState.supersededOffer, old.source)
            XCTAssertNil(rig.model.continuation)
            host.settle()
            try tap("wilted-player-mini-toggle")
            XCTAssertFalse(rig.player.isPlaying)
            await rig.model.waitForHandoff()
            selection.destination = "larder"
            await rig.model.updateContinuation(from: .init(nowPlaying: [old.source]))
            XCTAssertNil(rig.model.continuation)
            XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .local(local))
            try await retainPhoneMount(host, "transport-\(route)-return-320", labels: ["Seaside walk"])
            XCTAssertNil(host.element("wilted-listening-other"))
            XCTAssertNotNil(host.element("wilted-player-mini-toggle"))
            try await macPublishes(epoch: epoch + 10, playing: false, position: 285, at: now + 25)
            let latest = try await mac.fetchDeviceRecords()
            await rig.model.updateContinuation(from: latest)
            XCTAssertEqual(rig.model.continuation?.source.record.positionSeconds, 285)
            XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .local(local))
            try await retainPhoneMount(host, "transport-\(route)-fresh-320", labels: ["Seaside walk"])
            try tap("wilted-listening-other")
            XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .offer(entryID))
            XCTAssertNotNil(host.element("wilted-handoff-continue"))
            XCTAssertEqual(rig.player.item?.entryID, local)
            XCTAssertFalse(rig.player.isPlaying)
        }
    }

    func testRestorationSeeksPausesAutomaticAndDeclinedStartsDoNotClaimTheOffer() async throws {
        let rig = try await makeRig()
        let local = try await seedSecondEpisode(rig)
        let cached = await rig.cache.cachedEntries()
        let audio = try XCTUnwrap(cached[local])
        let paused = LibraryPlayer.Item(entryID: local, title: "Seaside walk", showTitle: "Field notes", fileURL: audio.url)
        try await macPublishes(epoch: 1, playing: false, position: 240, at: 1_000)
        await rig.model.refresh()
        let original = try XCTUnwrap(rig.model.continuation)
        func unchanged() {
            XCTAssertNil(rig.model.preferredPhoneEntry)
            XCTAssertNil(rig.model.handoffState.supersededOffer)
            XCTAssertEqual(rig.model.continuation, original)
        }
        XCTAssertTrue(rig.player.start(paused, autoplay: false))
        rig.player.seek(to: 35)
        rig.player.pause()
        unchanged()
        let row = try XCTUnwrap(rig.model.logicalRow(for: local))
        let declined = await rig.model.startCached(row, kind: .toggle, onlyIf: { _ in false })
        XCTAssertEqual(declined, .declined)
        unchanged()
        let automatic = await rig.model.startCached(row, kind: .automatic)
        XCTAssertEqual(automatic, .resumed)
        XCTAssertTrue(rig.player.isPlaying)
        rig.player.togglePlayPause()
        XCTAssertFalse(rig.player.isPlaying)
        unchanged()
        rig.player.authorizePlayback = { _ in false }
        rig.player.togglePlayPause()
        try await eventually("declined transport unloads") { rig.player.item == nil }
        unchanged()
    }

    func testCompactClipUndoAndErrorLeaveTheTransportAndMacOfferReachable() async throws {
        let rig = try await makeRig(notebookOutboxURL: scratch.appendingPathComponent("notebook-compact.json"))
        let local = try await seedSecondEpisode(rig)
        await rig.model.playCached(try XCTUnwrap(rig.model.logicalRow(for: local)))
        rig.player.pause()
        rig.player.seek(to: 45)
        await rig.model.waitForHandoff()
        XCTAssertTrue(rig.model.canCaptureNotebook(rig.player.item))
        try await macPublishes(epoch: 10, playing: false, position: 285, at: 1_025)
        await rig.model.refresh()
        rig.model.deviceLinked = true
        XCTAssertEqual(rig.model.continuation?.entryID, entryID)
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .local(local))
        await HostedAccessibility.prepare()
        let suite = "compact-clips-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tabs = HandoffTabs(selection: .init(), rig: rig, settings: LibrarySettingsStore(defaults: defaults))
        let host = HostedView(tabs, size: CGSize(width: 320, height: 568), dark: true)
        let state = rig.model.notebookPhoneState
        let before = rig.player.transportCount
        func tap(_ key: String) throws {
            let button = try XCTUnwrap(host.element(key), key)
            XCTAssertTrue(host.window.bounds.contains(button.frame), "\(key) \(button.frame)")
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, key)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, key)
            XCTAssertTrue(button.activate(), key)
            host.settle()
        }
        func checkControls() throws {
            let keys = ["back", "toggle", "forward", "save-clip"].map { "wilted-player-mini-\($0)" }
                + ["wilted-listening-other"]
            var previous: CGFloat = 0
            let status = try XCTUnwrap(host.element("wilted-player-mini-clip-status")).frame
            XCTAssertTrue(host.window.bounds.contains(status))
            for key in keys {
                let controls = host.elements().filter { $0.identifier == key }
                XCTAssertEqual(controls.count, 1, key)
                let frame = try XCTUnwrap(controls.first).frame
                XCTAssertTrue(host.window.bounds.contains(frame), "\(key) \(frame)")
                XCTAssertGreaterThanOrEqual(frame.width, 44, key)
                XCTAssertGreaterThanOrEqual(frame.height, 44, key)
                XCTAssertGreaterThanOrEqual(frame.minX, previous, key)
                XCTAssertLessThanOrEqual(frame.maxY, status.minY, key)
                previous = frame.maxX
            }
        }
        try await retainPhoneMount(host, "compact-before-clip-320", labels: ["Seaside walk"])
        try tap("wilted-player-mini-save-clip")
        try await eventually("clip saved") { state.lastCapturedEntryID != nil }
        let saved = try XCTUnwrap(state.lastCapturedEntryID, state.notice ?? "missing clip")
        XCTAssertEqual(state.entry(id: saved)?.sourceItemID, local)
        try await retainPhoneMount(host, "compact-saved-320", labels: ["Saved on this phone", "Undo"])
        try checkControls()
        try tap("wilted-player-mini-clip-undo")
        try await eventually("saved clip undone") { state.lastCapturedEntryID == nil }
        XCTAssertTrue(try XCTUnwrap(state.entry(id: saved, includeDeleted: true)).isDeleted)
        XCTAssertEqual(rig.player.transportCount, before)
        rig.player.seek(to: 0)
        await rig.model.waitForHandoff()
        let paused = rig.player.transportCount
        try tap("wilted-player-mini-save-clip")
        try await eventually("zero position refused") { state.notice?.contains("Play a little") == true }
        XCTAssertNil(state.lastCapturedEntryID)
        XCTAssertTrue(state.entries.isEmpty)
        try await retainPhoneMount(host, "compact-clip-error-320", labels: ["Play a little", "saving a moment"])
        try checkControls()
        XCTAssertNil(host.element("wilted-player-mini-clip-undo"))
        try tap("wilted-listening-other")
        try await retainPhoneMount(host, "compact-after-clip-offer-320", labels: ["Get audio and continue"])
        try tap("wilted-listening-local")
        XCTAssertEqual(rig.player.item?.entryID, local)
        XCTAssertFalse(rig.player.isPlaying)
        XCTAssertEqual(rig.player.transportCount, paused)
        XCTAssertNil(rig.model.continuationRequest)
    }

    func testLateContinuationCannotReplaceTheNextPhoneSelection() async throws {
        let rig = try await makeRig()
        let other = try await seedSecondEpisode(rig)
        try await macPublishes(epoch: 1, playing: false, position: 240, at: 1_000)
        await rig.model.refresh()
        rig.model.deviceLinked = true
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .offer(entryID))
        let resumed = Task { await rig.model.continueFromMac() }
        try await eventually("media request") {
            ((try? await self.mac.listIntents()) ?? []).contains { $0.action == .requestMedia(entryID: self.entryID) }
        }
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .transfer(entryID))
        let waiting = rig.model.waitingRows(excluding: entryID)
        XCTAssertEqual(waiting.map(\.id), [other])
        await rig.model.playCached(try XCTUnwrap(waiting.first))
        XCTAssertEqual(rig.player.item?.entryID, other)
        XCTAssertNil(rig.model.continuationRequest)
        try await macPublishMedia(rev1)
        await resumed.value
        await rig.model.waitForHandoff()
        let cache = await rig.cache.cachedEntries()
        XCTAssertEqual(cache[entryID]?.revisionID, rev1)
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .local(other))
        XCTAssertEqual(rig.player.item?.entryID, other)
        XCTAssertEqual(rig.player.status, .playing)
    }

    func testCompactListeningCanRevisitOfferWithListedAndUnlistedPausedItems() async throws {
        let rig = try await makeRig()
        let localID = try await seedSecondEpisode(rig)
        let cached = await rig.cache.cachedEntries()
        let audio = try XCTUnwrap(cached[localID])
        try await macPublishes(epoch: 1, playing: false, position: 240, at: 1_000)
        await rig.model.refresh()
        let offer = try XCTUnwrap(rig.model.continuation)
        await HostedAccessibility.prepare()
        let suite = "compact-listening-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for size in [CGSize(width: 320, height: 568), CGSize(width: 390, height: 844)] {
            for listed in [true, false] {
                let id = listed ? localID : try ItemID(rawValue: "unlisted")
                let paused = LibraryPlayer.Item(entryID: id, title: "Seaside walk", showTitle: "Field notes", fileURL: audio.url)
                rig.player.start(paused, autoplay: false)
                await rig.model.waitForHandoff()
                rig.model.deviceLinked = true
                rig.model.continuation = offer
                let view = HandoffTabs(selection: .init(), rig: rig, settings: LibrarySettingsStore(defaults: defaults))
                let hosted = HostedView(view, size: size, dark: listed)
                let name = listed ? "listed" : "unlisted"
                func tap(_ key: String) throws {
                    let button = try XCTUnwrap(hosted.element("wilted-listening-\(key)"), key)
                    XCTAssertTrue(hosted.window.bounds.contains(button.frame), key)
                    XCTAssertGreaterThanOrEqual(button.frame.height, 44, key)
                    XCTAssertGreaterThanOrEqual(button.frame.width, 44, key)
                    XCTAssertTrue(button.activate(), key)
                    hosted.settle()
                }
                try await retainPhoneMount(hosted, "compact-\(name)-offer-\(Int(size.width))", labels: ["Get audio and continue"])
                XCTAssertNotNil(hosted.element("wilted-listening-details"))
                XCTAssertNil(hosted.element("wilted-library-title-\(entryID.rawValue)"))
                let play = try XCTUnwrap(hosted.element("wilted-library-play-\(localID.rawValue)"))
                XCTAssertLessThanOrEqual(play.frame.maxY, hosted.window.bounds.height - 84)
                try tap("local")
                try await retainPhoneMount(hosted, "compact-\(name)-local-\(Int(size.width))", labels: ["Seaside walk"])
                XCTAssertNotNil(hosted.element("wilted-player-mini-toggle"))
                XCTAssertEqual(hosted.element("wilted-listening-details") != nil, listed)
                try tap("other")
                try await retainPhoneMount(hosted, "compact-\(name)-return-\(Int(size.width))", labels: ["Get audio and continue"])
                XCTAssertNotNil(hosted.element("wilted-handoff-continue"))
                XCTAssertNil(rig.model.continuationRequest)
                XCTAssertEqual(rig.player.item?.entryID, id)
                XCTAssertFalse(rig.player.isPlaying)
                if listed {
                    try tap("local")
                    await Task.yield()
                    hosted.settle()
                }
                try tap("details")
                try await eventually("pressed episode details") {
                    hosted.settle()
                    return hosted.element("wilted-library-detail-title") != nil
                }
            }
        }
    }

    func testCancelLeavesTheOriginalOfferActionableAndNeverStartsAudio() async throws {
        let rig = try await makeRig()
        try await macPublishes(epoch: 1, playing: false, position: 240, at: 1_000)
        await rig.model.refresh()
        rig.model.deviceLinked = false
        await rig.model.continueFromMac()
        XCTAssertNil(rig.model.continuationRequest)
        let unlinked = try await mac.listIntents()
        XCTAssertTrue(unlinked.isEmpty)
        rig.model.deviceLinked = true
        await HostedAccessibility.prepare()
        let suite = "queue-tabs-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let selection = HandoffTabs.Selection()
        let view = HandoffTabs(selection: selection, rig: rig, settings: LibrarySettingsStore(defaults: defaults))
        let hosted = HostedView(view, size: CGSize(width: 320, height: 568), dark: true)
        try await retainPhoneMount(hosted, "handoff-offer-320", labels: ["Get audio and continue", "Nothing else"])
        let start = try XCTUnwrap(hosted.element("wilted-handoff-continue"))
        XCTAssertTrue(start.activate())
        try await eventually("media request") { rig.model.mediaState(for: self.entryID).isInFlight }
        let token = rig.model.continuationRequest?.token
        XCTAssertNotNil(token)
        for route in ["new", "notebook", "larder"] {
            selection.destination = route
            await Task.yield()
            hosted.settle()
            XCTAssertEqual(rig.model.continuationRequest?.token, token)
            try await retainPhoneMount(hosted, "handoff-\(route)-320")
        }
        let other = HostedView(view, size: CGSize(width: 390, height: 844))
        try await retainPhoneMount(other, "handoff-larder-390")
        let cancel = try XCTUnwrap(hosted.element("wilted-handoff-cancel"))
        XCTAssertTrue(hosted.window.bounds.contains(cancel.frame))
        XCTAssertTrue(cancel.activate())
        await rig.model.waitForMedia(entryID: entryID)
        hosted.settle()
        try await retainPhoneMount(hosted, "handoff-canceled-320", labels: ["Download canceled", "Nothing else"])
        try await retainPhoneMount(other, "handoff-canceled-390", labels: ["Download canceled", "Nothing else"])
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.model.handoffMessage, "Download canceled. You can try again.")
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .offer(entryID))
        rig.model.withdrawContinuation()
        XCTAssertEqual(LibraryListeningSlot.resolve(rig.model, rig.player), .empty)
    }

    func testStartingBWhileAPlaysSavesAPosition() async throws {
        let rig = try await makeRig(cached: rev1)
        let itemA = try await item(rig)
        let idB = try await seedSecondEpisode(rig)
        let cachedEntries = await rig.cache.cachedEntries()
        let cachedB = try XCTUnwrap(cachedEntries[idB])
        let itemB = LibraryPlayer.Item(entryID: idB, title: "B", showTitle: "Show", fileURL: cachedB.url)

        rig.player.start(itemA)
        rig.engine.currentTime = 42
        rig.player.refreshPosition()
        await rig.model.waitForHandoff()

        rig.player.start(itemB)
        await rig.model.waitForHandoff()

        XCTAssertEqual(rig.model.handoffState.ownPositions[itemA.entryID]?.record.positionSeconds, 42)
    }
}

private struct HandoffTabs: View {
    @MainActor final class Selection: ObservableObject {
        @Published var destination = "larder"
    }
    @ObservedObject var selection: Selection
    let rig: LibraryHandoffModelTests.Rig
    let settings: LibrarySettingsStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        LibraryQueueTabs(model: rig.model, player: rig.player, settings: settings,
                         destination: $selection.destination, onExpand: {}, onSettings: {}, onAdd: {})
            .tint(WiltedTheme.color(.wiltedLeaf, scheme: scheme))
    }
}
