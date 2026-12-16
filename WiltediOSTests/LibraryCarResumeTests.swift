import CryptoKit
import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedPlayback
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryCarResumeTests: XCTestCase {
    private let owner = "synthetic-owner"
    private let portUID = "synthetic-car-port"
    private let date = Date()
    private let entry = try! ItemID(rawValue: "synthetic-entry")
    private let revision = try! RevisionID(rawValue: "synthetic-revision")
    private var scratch: URL!

    private struct Rig {
        let runtime: LibraryRuntime
        let remote: PlayerFakeRemote
        let player: LibraryPlayer
        let events: PlayerFakeEvents
        let engine: PlayerFakeEngine
        let store: LibraryCarResumeStore
        let resume: LibraryCarResume
        let route: RouteState
        let gate: GatedMediaCache
        @MainActor var model: LibraryAppModel { runtime.model }
    }

    private struct PlayerRig {
        let player: LibraryPlayer
        let events: PlayerFakeEvents
        let engine: PlayerFakeEngine
        let store: LibraryCarResumeStore
        let resume: LibraryCarResume
    }

    @MainActor private final class RouteState {
        var digest: String?
        var knownNonCarExternalRoute = false
        var ordinaryIdentity = "fixture-output"
        var onProbe: (@MainActor () -> Void)?
        var observation: LibraryCarRouteObservation {
            if let digest { return .car(digest) }
            if knownNonCarExternalRoute { return .ordinary(ordinaryIdentity) }
            return .ambiguous
        }
    }

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-car-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: scratch) }

    func testMarkerRoundTripsWithPrivateFileProtectionAndExactOwner() throws {
        let store = LibraryCarResumeStore(url: scratch.appendingPathComponent("resume.json"))
        let evidence = evidence(at: date)
        store.save(evidence)

        XCTAssertEqual(store.load(now: date, ownerToken: owner), evidence)
        XCTAssertTrue(LibraryCarResumeStore.writingOptions.contains(.atomic))
        XCTAssertTrue(LibraryCarResumeStore.writingOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        let attributes = try FileManager.default.attributesOfItem(atPath: store.url!.path)
        if let reported = attributes[.protectionKey] {
            XCTAssertEqual(reported as? FileProtectionType, LibraryFileProtection.readableWhileLocked)
        } else {
#if !targetEnvironment(simulator)
            XCTFail("the device did not expose the protected file class")
#endif
        }
        XCTAssertNil(store.load(now: date, ownerToken: "another-owner"))
    }

    func testExpiredFutureAndMalformedCarDigestsAreRejected() throws {
        let store = LibraryCarResumeStore(url: scratch.appendingPathComponent("resume.json"))
        store.save(evidence(at: date.addingTimeInterval(-8 * 24 * 60 * 60)))
        XCTAssertNil(store.load(now: date, ownerToken: owner))

        store.save(evidence(at: date.addingTimeInterval(1)))
        XCTAssertNil(store.load(now: date, ownerToken: owner))

        let corrupt = LibraryCarResumeEvidence(
            ownerDigest: LibraryCarResumeEvidence.digest(owner), entryID: entry, revisionID: revision,
            carPortDigest: "raw-car-port", position: 12, recordedAt: date)
        store.save(corrupt)
        XCTAssertNil(store.load(now: date, ownerToken: owner))
    }

    func testRouteReducerKeepsCarIdentityAcrossInterruptionAfterSpeakerFallback() {
        var reducer = LibraryCarAudioRouteReducer()
        reducer.observe(currentCarPortUID: portUID)
        XCTAssertEqual(reducer.interruptionEvent(currentCarPortUID: nil, routeDisconnected: true, competingAudio: false),
                       .carInterruptionBegan(portUID: portUID))
        XCTAssertEqual(reducer.oldDeviceEvent(previousCarPortUID: portUID, competingAudio: false),
                       .carRouteLost(portUID: portUID))
        XCTAssertEqual(reducer.oldDeviceEvent(previousCarPortUID: nil, competingAudio: false), .routeLost)
        XCTAssertEqual(reducer.interruptionEvent(currentCarPortUID: portUID, routeDisconnected: true, competingAudio: true), .interruptionBegan)
    }

    func testRouteFirstInterruptionRequiresRouteDisconnectedReasonAndRetainsIdentityForReconnect() {
        var paired = LibraryCarAudioRouteReducer()
        paired.observe(currentCarPortUID: portUID)
        XCTAssertEqual(paired.oldDeviceEvent(previousCarPortUID: portUID, competingAudio: false), .carRouteLost(portUID: portUID))
        paired.observe(currentCarPortUID: nil, preservingPairedDisconnect: true)
        XCTAssertEqual(paired.interruptionEvent(currentCarPortUID: nil, routeDisconnected: true, competingAudio: false),
                       .carInterruptionBegan(portUID: portUID), "the immediate paired route-disconnect reason identifies the car")

        var unrelated = LibraryCarAudioRouteReducer()
        unrelated.observe(currentCarPortUID: portUID)
        _ = unrelated.oldDeviceEvent(previousCarPortUID: portUID, competingAudio: false)
        unrelated.observe(currentCarPortUID: nil, preservingPairedDisconnect: true)
        XCTAssertEqual(unrelated.interruptionEvent(currentCarPortUID: nil, routeDisconnected: false, competingAudio: false), .interruptionBegan,
                       "a call interruption after route loss is unrelated")
        XCTAssertEqual(unrelated.interruptionEvent(currentCarPortUID: nil, routeDisconnected: true, competingAudio: false), .interruptionBegan,
                       "an unrelated interruption consumes the paired identity")

        var activeCar = LibraryCarAudioRouteReducer()
        activeCar.observe(currentCarPortUID: portUID)
        XCTAssertEqual(activeCar.interruptionEvent(currentCarPortUID: portUID, routeDisconnected: false, competingAudio: false), .interruptionBegan,
                       "an ordinary interruption while car audio is active is not a car disconnect")
    }

    func testStaleCarDisconnectIdentityExpiresOnHeadphoneOrSameCarReconnect() {
        var headphones = LibraryCarAudioRouteReducer()
        headphones.observe(currentCarPortUID: portUID)
        _ = headphones.oldDeviceEvent(previousCarPortUID: portUID, competingAudio: false)
        headphones.observe(currentCarPortUID: nil, preservingPairedDisconnect: true)
        headphones.observe(currentCarPortUID: nil)
        XCTAssertEqual(headphones.interruptionEvent(currentCarPortUID: nil, routeDisconnected: true, competingAudio: false), .interruptionBegan,
                       "a later headphone disconnect cannot reuse the old car identity")

        var reconnectedCar = LibraryCarAudioRouteReducer()
        reconnectedCar.observe(currentCarPortUID: portUID)
        _ = reconnectedCar.oldDeviceEvent(previousCarPortUID: portUID, competingAudio: false)
        reconnectedCar.observe(currentCarPortUID: nil, preservingPairedDisconnect: true)
        reconnectedCar.observe(currentCarPortUID: portUID)
        XCTAssertEqual(reconnectedCar.interruptionEvent(currentCarPortUID: portUID, routeDisconnected: true, competingAudio: false),
                       .carInterruptionBegan(portUID: portUID), "a new event while the car is active is attributed from its fresh route")
        reconnectedCar.observe(currentCarPortUID: nil)
        XCTAssertEqual(reconnectedCar.interruptionEvent(currentCarPortUID: nil, routeDisconnected: true, competingAudio: false), .interruptionBegan,
                       "after the car leaves, its identity cannot label a later headphone disconnect")
    }

    func testOnlyActiveCarPlaybackArmsAndDuplicateDisconnectCoalesces() throws {
        let rig = makeRig()
        var writes = 0
        rig.resume.onCarDisconnect = { candidate, uid in
            writes += 1
            rig.store.save(self.evidence(at: self.date, item: candidate.item, position: candidate.position, uid: uid))
        }
        XCTAssertTrue(rig.player.start(item(), at: 125))

        rig.events.send(.carRouteLost(portUID: portUID))
        let saved = try XCTUnwrap(rig.store.load(now: date, ownerToken: owner))
        XCTAssertEqual(saved.entryID, entry)
        XCTAssertEqual(saved.revisionID, revision)
        XCTAssertEqual(saved.position, 125)
        XCTAssertEqual(rig.player.status, .paused)

        rig.events.send(.carRouteLost(portUID: portUID))
        XCTAssertEqual(writes, 1, "a duplicate disconnect must keep the first marker")
        XCTAssertEqual(rig.store.load(now: date, ownerToken: owner), saved)
    }

    func testInterruptionThenCarDisconnectPreservesPlayingIntent() throws {
        let rig = makeRig()
        rig.resume.onCarDisconnect = { candidate, uid in
            rig.store.save(self.evidence(at: self.date, item: candidate.item, position: candidate.position, uid: uid))
        }
        XCTAssertTrue(rig.player.start(item(), at: 82))

        rig.events.send(.carInterruptionBegan(portUID: portUID))
        XCTAssertEqual(rig.player.status, .paused)
        rig.events.send(.carRouteLost(portUID: portUID))

        XCTAssertEqual(rig.store.load(now: date, ownerToken: owner)?.position, 82)
    }

    func testPauseHeadphoneLossAndUnrelatedInterruptionDoNotArmOrConsumeMarker() throws {
        let rig = makeRig()
        rig.resume.onCarDisconnect = { candidate, uid in
            rig.store.save(self.evidence(at: self.date, item: candidate.item, position: candidate.position, uid: uid))
        }
        XCTAssertTrue(rig.player.start(item(), at: 40))
        rig.player.pause()
        rig.events.send(.carRouteLost(portUID: portUID))
        XCTAssertNil(rig.store.load(now: date, ownerToken: owner))

        XCTAssertTrue(rig.player.start(item(), at: 55))
        rig.events.send(.routeLost)
        XCTAssertNil(rig.store.load(now: date, ownerToken: owner))

        rig.events.send(.interruptionBegan)
        rig.events.send(.carRouteLost(portUID: portUID))
        XCTAssertNil(rig.store.load(now: date, ownerToken: owner))

        rig.store.save(evidence(at: date))
        rig.events.send(.interruptionBegan)
        rig.events.send(.interruptionEnded(shouldResume: true))
        XCTAssertNotNil(rig.store.load(now: date, ownerToken: owner), "an unrelated resume hint must not claim the car marker")
        XCTAssertEqual(rig.player.status, .paused)
    }

    func testColdPlayBeforeAndAfterPrepareResumesExactCachedRevisionAndPosition() async throws {
        for playBeforePrepare in [false, true] {
            let targetID = id("b"), revisionID = try revisionFor(targetID)
            let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: revisionID, markerPosition: 147)
            if !playBeforePrepare { await rig.runtime.prepare() }
            XCTAssertNotEqual(rig.model.remoteResumeRow?.id, targetID, "Mac order's first eligible row must differ from the marker")
            rig.route.digest = LibraryCarResume.digestCarPort(portUID)
            rig.runtime.bootstrapBackgroundEntryPoints()
            XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
            await rig.runtime.carResume.requestResumeAndWait()
            XCTAssertEqual(rig.player.item?.entryID, targetID)
            XCTAssertEqual(rig.player.item?.cachedRevisionID, revisionID)
            XCTAssertEqual(rig.player.position, 147)
            XCTAssertEqual(rig.engine.loads.count, 1)
            XCTAssertNotEqual(rig.player.item?.entryID, rig.model.remoteResumeRow?.id)
        }
    }

    func testWrongRouteLeavesMarkerForLaterPlayAndCoalescesStarts() async throws {
        let rig = try await makeRuntimeRig()
        await rig.runtime.prepare()
        let target = try targetRow(rig)
        rig.runtime.carResume.store.save(evidence(at: date, itemID: target.id, revisionID: try revisionFor(target.id), position: 91))
        rig.runtime.bootstrapBackgroundEntryPoints()
        let handler = try XCTUnwrap(rig.remote.handler)
        XCTAssertTrue(handler(.play))
        XCTAssertTrue(handler(.play), "a concurrent request joins the same claim")
        rig.route.digest = LibraryCarResume.digestCarPort("different-car-port")
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.engine.loads.count, 0)
        XCTAssertNotNil(rig.runtime.carResume.store.load(now: date, ownerToken: owner), "a different car port preserves evidence")

        rig.route.digest = nil
        XCTAssertTrue(handler(.play))
        XCTAssertTrue(handler(.play), "a concurrent request joins the same claim")
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.engine.loads.count, 0)
        XCTAssertNotNil(rig.runtime.carResume.store.load(now: date, ownerToken: owner), "a missing car route preserves evidence")

        rig.route.digest = LibraryCarResume.digestCarPort(portUID)
        XCTAssertTrue(handler(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertEqual(rig.player.item?.entryID, target.id)
        XCTAssertEqual(rig.engine.loads.count, 1, "coalesced triggers produce one engine start")
    }

    func testIdlePauseCancelsMarkerAndPlainPlayStillUsesNormalResume() async throws {
        let rig = try await makeRuntimeRig()
        await rig.runtime.prepare()
        let target = try targetRow(rig)
        rig.runtime.carResume.store.save(evidence(at: date, itemID: target.id, revisionID: try revisionFor(target.id), position: 91))
        rig.runtime.bootstrapBackgroundEntryPoints()
        let handler = try XCTUnwrap(rig.remote.handler)
        XCTAssertTrue(handler(.play))
        _ = handler(.pause)
        XCTAssertNil(rig.runtime.carResume.store.load(now: date, ownerToken: owner))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertNil(rig.player.item, "idle Pause prevents the parked marker from starting")
        XCTAssertEqual(rig.engine.loads.count, 0)

        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await waitUntil { rig.player.isPlaying }
        XCTAssertEqual(rig.player.item?.entryID, rig.model.remoteResumeRow?.id, "normal explicit Play remains available without a car marker")
        XCTAssertEqual(rig.engine.loads.count, 1)
    }

    func testConfirmedHeadphonesUseNormalRemotePlayAndNeverRunConditionalResume() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let playRig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 91)
        await playRig.runtime.prepare()
        playRig.route.knownNonCarExternalRoute = true
        playRig.route.ordinaryIdentity = "built-in-speaker"
        playRig.runtime.bootstrapBackgroundEntryPoints()
        XCTAssertTrue(try XCTUnwrap(playRig.remote.handler)(.play))
        await waitUntil { playRig.player.isPlaying }
        XCTAssertEqual(playRig.player.item?.entryID, playRig.model.remoteResumeRow?.id)
        XCTAssertNotEqual(playRig.player.item?.entryID, targetID)
        XCTAssertNil(playRig.store.load(now: Date().addingTimeInterval(60), ownerToken: owner), "explicit headphone Play invalidates the car marker")
        XCTAssertEqual(playRig.engine.loads.count, 1)

        let toggleRig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 91)
        await toggleRig.runtime.prepare()
        let loadedRow = try XCTUnwrap(toggleRig.model.remoteResumeRow)
        let loadedCache = await toggleRig.model.mediaCache.cachedEntries()
        let loadedMedia = try XCTUnwrap(loadedCache[loadedRow.id])
        let loadedItem = LibraryPlayer.Item(entryID: loadedRow.id, title: loadedRow.title, showTitle: loadedRow.showTitle,
                                            fileURL: loadedMedia.url, cachedRevisionID: loadedMedia.revisionID)
        XCTAssertTrue(toggleRig.player.start(loadedItem, at: 38))
        toggleRig.player.pause()
        toggleRig.store.save(evidence(at: date, itemID: targetID, revisionID: targetRevision, position: 91))
        toggleRig.route.knownNonCarExternalRoute = true
        toggleRig.runtime.bootstrapBackgroundEntryPoints()
        XCTAssertTrue(try XCTUnwrap(toggleRig.remote.handler)(.togglePlayPause))
        await waitUntil { toggleRig.player.status == .playing }
        XCTAssertEqual(toggleRig.player.item?.entryID, loadedRow.id)
        XCTAssertEqual(toggleRig.player.status, .playing, "paused Toggle uses normal headphone playback")
        XCTAssertNil(toggleRig.store.load(now: Date().addingTimeInterval(60), ownerToken: owner))

        for trigger in ["shortcut", "hint"] {
            let conditionalRig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 91)
            await conditionalRig.runtime.prepare()
            conditionalRig.route.knownNonCarExternalRoute = true
            if trigger == "shortcut" {
                await conditionalRig.runtime.carResume.requestResumeAndWait()
            } else {
                conditionalRig.events.send(.carInterruptionBegan(portUID: portUID))
                conditionalRig.events.send(.interruptionEnded(shouldResume: true))
                await conditionalRig.runtime.carResume.requestResumeAndWait()
            }
            XCTAssertNil(conditionalRig.player.item, "\(trigger) never plays a car marker on headphones")
            XCTAssertEqual(conditionalRig.engine.loads.count, 0)
            XCTAssertNotNil(conditionalRig.store.load(now: Date().addingTimeInterval(60), ownerToken: owner),
                            "a conditional request preserves the marker while carAudio is settling")
        }
    }

    func testExplicitPlayJoinsConditionalOrdinaryProbe() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 91)
        await rig.runtime.prepare()
        rig.route.knownNonCarExternalRoute = true
        rig.runtime.bootstrapBackgroundEntryPoints()
        var joined = false, handled = false
        rig.route.onProbe = {
            guard !joined else { return }
            joined = true
            handled = rig.remote.handler?(.play) == true
        }
        XCTAssertTrue(rig.runtime.carResume.requestResume())
        await rig.runtime.carResume.requestResumeAndWait()
        await waitUntil { rig.player.isPlaying }
        XCTAssertTrue(joined && handled)
        XCTAssertNotEqual(rig.player.item?.entryID, targetID)
        XCTAssertEqual(rig.player.item?.entryID, rig.model.remoteResumeRow?.id)
        XCTAssertEqual(rig.engine.loads.count, 1)
        XCTAssertNil(rig.store.load(now: date, ownerToken: owner))
    }
    func testBluetoothFirstSampleDoesNotCancelBeforeMatchingCarSettles() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 144,
                                           routeAfterProbeCount: 2)
        await rig.runtime.prepare()
        rig.route.knownNonCarExternalRoute = true
        rig.runtime.bootstrapBackgroundEntryPoints()
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertEqual(rig.player.item?.entryID, targetID)
        XCTAssertEqual(rig.player.item?.cachedRevisionID, targetRevision)
        XCTAssertEqual(rig.player.position, 144)
        XCTAssertEqual(rig.engine.loads.count, 1)
    }
    func testChangedOrdinaryOutputDuringProbeCannotFallBack() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 144)
        await rig.runtime.prepare()
        rig.route.knownNonCarExternalRoute = true
        rig.runtime.bootstrapBackgroundEntryPoints()
        var changed = false
        rig.route.onProbe = {
            guard !changed else { return }
            changed = true
            rig.route.ordinaryIdentity = "different-output"
        }
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertTrue(changed)
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.engine.loads.count, 0)
        XCTAssertNotNil(rig.store.load(now: date, ownerToken: owner), "a route change preserves the pending marker")
    }
    func testEvidencePositionIsOfflineFallbackOnlyWhenNoSameRevisionPositionExists() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision,
                                           markerPosition: 188, seedOwnPosition: false)
        await rig.runtime.prepare()
        rig.route.digest = LibraryCarResume.digestCarPort(portUID)
        rig.runtime.bootstrapBackgroundEntryPoints()
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertEqual(rig.player.item?.entryID, targetID)
        XCTAssertEqual(rig.player.position, 188)
    }
    func testValidSameRevisionZeroPositionBeatsEvidenceFallback() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision,
                                           markerPosition: 0, seedOwnPosition: true)
        await rig.runtime.prepare()
        rig.store.save(evidence(at: date, itemID: targetID, revisionID: targetRevision, position: 188))
        rig.route.digest = LibraryCarResume.digestCarPort(portUID)
        rig.runtime.bootstrapBackgroundEntryPoints()
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertEqual(rig.player.item?.entryID, targetID)
        XCTAssertEqual(rig.player.position, 0, "a valid same-revision zero is a saved position")
    }
    func testColdPrepareKeepsMarkerUntilCacheInventoryCompletes() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 166)
        await rig.gate.arm()
        let prepare = Task { await rig.runtime.prepare() }
        let inventoryDeadline = ContinuousClock.now + .seconds(3)
        while !(await rig.gate.isHeld), ContinuousClock.now < inventoryDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let inventoryHeld = await rig.gate.isHeld
        XCTAssertTrue(inventoryHeld)
        XCTAssertNil(rig.model.media[targetID], "cold media inventory has not published yet")
        XCTAssertNotNil(rig.store.load(now: date, ownerToken: owner), "an incomplete inventory cannot invalidate the marker")
        await rig.gate.release()
        await prepare.value
        XCTAssertEqual(rig.model.media[targetID], .onPhone)

        rig.route.digest = LibraryCarResume.digestCarPort(portUID)
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertEqual(rig.player.item?.entryID, targetID)
        XCTAssertEqual(rig.player.item?.cachedRevisionID, targetRevision)
        XCTAssertEqual(rig.player.position, 166)
    }
    func testPauseDuringStableOutputProbeCancelsWithoutFallback() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 166)
        await rig.runtime.prepare()
        rig.route.knownNonCarExternalRoute = true
        rig.runtime.bootstrapBackgroundEntryPoints()
        var pausedDuringProbe = false
        rig.route.onProbe = {
            guard !pausedDuringProbe else { return }
            pausedDuringProbe = true
            _ = rig.remote.handler?(.pause)
        }
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        for _ in 0..<100 { if pausedDuringProbe { break }; await Task.yield() }
        XCTAssertTrue(pausedDuringProbe)
        XCTAssertNil(rig.store.load(now: Date().addingTimeInterval(60), ownerToken: owner))
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.engine.loads.count, 0)
    }

    func testExplicitSelectionRouteLossAndIdlePauseCancelHeldAdmission() async throws {
        for resolution in ["select", "route-loss", "pause"] {
            let targetID = id("b"), targetRevision = try revisionFor(targetID)
            let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 91)
            await rig.runtime.prepare()
            let target = try XCTUnwrap(rig.model.queued.first { $0.id == targetID })
            rig.route.digest = LibraryCarResume.digestCarPort(portUID)
            await rig.gate.arm()
            rig.runtime.bootstrapBackgroundEntryPoints()
            XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
            let obsolete = Task { await rig.runtime.carResume.requestResumeAndWait() }
            for _ in 0..<500 {
                if await rig.gate.isHeld { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let isHeld = await rig.gate.isHeld
            XCTAssertTrue(isHeld, "the car start is held inside cache admission")

            switch resolution {
            case "select":
                let explicit = await rig.model.startCached(target, kind: .select)
                XCTAssertTrue(explicit.opensNowPlaying)
                XCTAssertEqual(rig.player.item?.entryID, targetID)
            case "route-loss":
                rig.route.digest = nil
                rig.events.send(.carRouteLost(portUID: portUID))
                XCTAssertNil(rig.player.item)
            default:
                _ = try XCTUnwrap(rig.remote.handler)(.pause)
                XCTAssertNil(rig.player.item)
            }
            await rig.gate.release()
            await obsolete.value
            XCTAssertEqual(rig.engine.loads.count, resolution == "select" ? 1 : 0)
            XCTAssertEqual(rig.player.item?.entryID, resolution == "select" ? targetID : nil)
            if resolution != "select" { XCTAssertNotEqual(rig.player.status, .playing) }
            if resolution == "route-loss" {
                XCTAssertNotNil(rig.store.load(now: date, ownerToken: owner), "a transient route loss preserves the marker")
            } else {
                XCTAssertNil(rig.store.load(now: date, ownerToken: owner), "an explicit command cancels the marker")
            }
        }
    }

    func testSeekAndRateCancelPendingCarStart() async throws {
        for command in [LibraryRemoteCommand.seek(to: 20), .setRate(1.5)] {
            let rig = try await makeRuntimeRig(markerTarget: id("b"), markerRevision: try revisionFor(id("b")), markerPosition: 90)
            await rig.runtime.prepare()
            rig.route.knownNonCarExternalRoute = true
            rig.runtime.bootstrapBackgroundEntryPoints()
            rig.route.onProbe = { _ = rig.remote.handler?(command) }
            XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
            await rig.runtime.carResume.requestResumeAndWait()
            XCTAssertNil(rig.store.load(now: date, ownerToken: owner), "a seek or rate command supersedes the pending Play")
            XCTAssertEqual(rig.engine.loads.count, 0)
        }
    }
    func testNaturalEndInvalidatesPendingResumeEvidence() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 90)
        await rig.runtime.prepare()
        rig.player.apply(.init(defaultSpeed: 1, skipBackSeconds: 10, skipForwardSeconds: 30, autoPlayNext: false))
        let target = try XCTUnwrap(rig.model.queued.first { $0.id == targetID })
        let loaded = await rig.model.startCached(target, kind: .select)
        XCTAssertTrue(loaded.opensNowPlaying)
        rig.store.save(evidence(at: date, itemID: targetID, revisionID: targetRevision, position: 90))
        rig.route.knownNonCarExternalRoute = true
        rig.runtime.bootstrapBackgroundEntryPoints()
        var ended = false
        rig.route.onProbe = {
            guard !ended else { return }
            ended = true
            rig.engine.finishNaturally()
        }
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertTrue(ended)
        XCTAssertEqual(rig.player.status, .ended)
        XCTAssertEqual(rig.player.item?.entryID, targetID)
        XCTAssertNil(rig.store.load(now: date, ownerToken: owner))
        XCTAssertEqual(rig.engine.loads.count, 1, "natural completion cannot restart the parked item")
    }
    func testConnectedCarSceneVetoesStableSpeakerFallback() async throws {
        let rig = try await makeRuntimeRig(markerTarget: id("b"), markerRevision: try revisionFor(id("b")), markerPosition: 90)
        await rig.runtime.prepare()
        rig.route.knownNonCarExternalRoute = true
        rig.model.tickState.carConnected = true
        rig.runtime.bootstrapBackgroundEntryPoints()
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.engine.loads.count, 0)
        XCTAssertNotNil(rig.store.load(now: date, ownerToken: owner), "a connected CarPlay scene vetoes non-car fallback")
    }
    func testMatchingInterruptionEndParksUntilReconnectThenShortcutResumes() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 205)
        await rig.runtime.prepare()
        rig.events.send(.carInterruptionBegan(portUID: portUID))
        rig.events.send(.interruptionEnded(shouldResume: true))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertNil(rig.player.item, "a positive interruption hint cannot play after the car is gone")
        XCTAssertNotNil(rig.runtime.carResume.store.load(now: date, ownerToken: owner), "an unsuccessful route probe keeps the marker")

        rig.route.digest = LibraryCarResume.digestCarPort(portUID)
        await rig.runtime.carResume.requestResumeAndWait() // Optional silent Shortcut request.
        XCTAssertEqual(rig.player.item?.entryID, targetID)
        XCTAssertEqual(rig.player.item?.cachedRevisionID, targetRevision)
        XCTAssertEqual(rig.player.position, 205)
        XCTAssertEqual(rig.engine.loads.count, 1)
    }
    func testMatchingInterruptionHintResumesWhenCarReturnsWithoutShortcut() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let rig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 205,
                                           routeAfterProbeCount: 2)
        await rig.runtime.prepare()
        rig.events.send(.carInterruptionBegan(portUID: portUID))
        rig.events.send(.interruptionEnded(shouldResume: true))
        await waitUntil { rig.player.isPlaying }
        XCTAssertEqual(rig.player.item?.entryID, targetID)
        XCTAssertEqual(rig.player.item?.cachedRevisionID, targetRevision)
        XCTAssertEqual(rig.engine.loads.count, 1, "the matching positive hint owns the only start")
    }
    func testOwnerMismatchAndChangedRestoredStoryItemNeverFallBack() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let wrongOwnerRig = try await makeRuntimeRig()
        wrongOwnerRig.store.save(LibraryCarResumeEvidence(
            ownerDigest: LibraryCarResumeEvidence.digest("different-owner"), entryID: targetID,
            revisionID: targetRevision, carPortDigest: LibraryCarResume.digestCarPort(portUID),
            position: 100, recordedAt: date))
        await wrongOwnerRig.runtime.prepare()
        wrongOwnerRig.route.digest = LibraryCarResume.digestCarPort(portUID)
        await wrongOwnerRig.runtime.carResume.requestResumeAndWait()
        XCTAssertNil(wrongOwnerRig.player.item, "owner mismatch cannot select another row")
        XCTAssertEqual(wrongOwnerRig.engine.loads.count, 0)

        let storyRig = try await makeRuntimeRig(markerTarget: targetID, markerRevision: targetRevision, markerPosition: 100)
        await storyRig.runtime.prepare()
        let cachedEntries = await storyRig.model.mediaCache.cachedEntries()
        let cached = try XCTUnwrap(cachedEntries[targetID])
        let storyItem = LibraryPlayer.Item(entryID: targetID, title: "Restored story", showTitle: "Fixture",
                                           fileURL: cached.url, storyRequestID: "restored-story",
                                           cachedRevisionID: cached.revisionID)
        XCTAssertNotNil(storyRig.store.load(now: date, ownerToken: owner))
        XCTAssertTrue(storyRig.player.start(storyItem, at: 42, autoplay: false, automatic: true))
        XCTAssertNil(storyRig.store.load(now: date, ownerToken: owner), "the production restored-story start clears old car evidence")
        storyRig.store.save(evidence(at: date, itemID: targetID, revisionID: targetRevision, position: 100))
        XCTAssertNotNil(storyRig.store.load(now: date, ownerToken: owner), "reseed evidence to check replacement of a loaded story")
        storyRig.route.digest = LibraryCarResume.digestCarPort(portUID)
        await storyRig.runtime.carResume.requestResumeAndWait()
        XCTAssertEqual(storyRig.player.item?.entryID, targetID)
        XCTAssertEqual(storyRig.player.item?.cachedRevisionID, targetRevision)
        XCTAssertEqual(storyRig.player.item?.storyRequestID, "restored-story")
        XCTAssertEqual(storyRig.engine.loads.count, 1, "same raw ID and revision never replace the story")
        XCTAssertNil(storyRig.store.load(now: date, ownerToken: owner))
    }

    func testWarmRouteLossSavesAndResumesTheExactInterruptedItem() async throws {
        let rig = try await makeRuntimeRig()
        await rig.runtime.prepare()
        let target = try targetRow(rig)
        let cache = await rig.model.mediaCache.cachedEntries()
        let cached = try XCTUnwrap(cache[target.id])
        let item = LibraryPlayer.Item(entryID: target.id, title: target.title, showTitle: target.showTitle,
                                      fileURL: cached.url, cachedRevisionID: cached.revisionID)
        XCTAssertTrue(rig.player.start(item, at: 123))
        rig.engine.currentTime = 123
        rig.events.send(.carRouteLost(portUID: portUID))
        XCTAssertEqual(rig.runtime.carResume.store.load(now: Date().addingTimeInterval(60), ownerToken: owner)?.position, 123)
        XCTAssertEqual(rig.player.status, .paused)

        rig.route.digest = LibraryCarResume.digestCarPort(portUID)
        rig.runtime.bootstrapBackgroundEntryPoints()
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await rig.runtime.carResume.requestResumeAndWait()
        XCTAssertEqual(rig.player.item?.entryID, target.id)
        XCTAssertEqual(rig.player.item?.cachedRevisionID, cached.revisionID)
        XCTAssertEqual(rig.player.position, 123)
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.engine.loads.count, 1, "warm resume reuses the admitted audio")
    }

    func testActualCarDisconnectRoundTripsThroughFreshOfflineRuntime() async throws {
        let targetID = id("b"), targetRevision = try revisionFor(targetID)
        let fixtureRoot = scratch.appendingPathComponent("cold-round-trip")
        let warm = try await makeRuntimeRig(persistentRoot: fixtureRoot)
        await warm.runtime.prepare()
        let row = try XCTUnwrap(warm.model.queued.first { $0.id == targetID })
        let cachedEntries = await warm.model.mediaCache.cachedEntries()
        let cached = try XCTUnwrap(cachedEntries[targetID])
        XCTAssertEqual(cached.revisionID, targetRevision)
        let item = LibraryPlayer.Item(entryID: targetID, title: row.title, showTitle: row.showTitle,
                                      fileURL: cached.url, cachedRevisionID: targetRevision)
        XCTAssertTrue(warm.player.start(item, at: 176))
        warm.engine.currentTime = 176
        warm.events.send(.carRouteLost(portUID: portUID))
        XCTAssertEqual(warm.store.load(now: Date().addingTimeInterval(60), ownerToken: owner)?.position, 176)

        let cold = try await makeRuntimeRig(persistentRoot: fixtureRoot, seedMedia: false)
        await cold.runtime.prepare()
        cold.route.digest = LibraryCarResume.digestCarPort(portUID)
        XCTAssertTrue(try XCTUnwrap(cold.remote.handler)(.play))
        await cold.runtime.carResume.requestResumeAndWait()
        XCTAssertEqual(cold.player.item?.entryID, targetID)
        XCTAssertEqual(cold.player.item?.cachedRevisionID, targetRevision)
        XCTAssertEqual(cold.player.position, 176)
        XCTAssertEqual(cold.engine.loads.count, 1)
    }

    func testRevisionMismatchAndFinishedItemNeverFallBackToFirstRow() async throws {
        for rejection in ["revision", "finished"] {
            let rig = try await makeRuntimeRig()
            await rig.runtime.prepare()
            let target = try targetRow(rig)
            let actualRevision = try revisionFor(target.id)
            let markerRevision = rejection == "revision" ? self.revision : actualRevision
            rig.runtime.carResume.store.save(evidence(at: date, itemID: target.id, revisionID: markerRevision, position: 91))
            if rejection == "finished" { rig.model.rememberFinishedHere(target.id) }
            rig.route.digest = LibraryCarResume.digestCarPort(portUID)
            await rig.runtime.carResume.requestResumeAndWait()
            XCTAssertNil(rig.player.item, "\(rejection) rejection must not pick another queue row")
            XCTAssertEqual(rig.engine.loads.count, 0)
        }
    }

    private func makeRuntimeRig(
        markerTarget: ItemID? = nil, markerRevision: RevisionID? = nil, markerPosition: Double = 0,
        persistentRoot: URL? = nil, seedMedia: Bool = true, routeAfterProbeCount: Int? = nil,
        seedOwnPosition: Bool = true
    ) async throws -> Rig {
        let suite = "wilted.car.resume.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(LibrarySortOption.macOrder.rawValue, forKey: LibrarySettingsStore.listSortKey)
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: owner)
        let phone = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: owner)
        let show = LibrarySource(id: id("show"), kind: .podcastFeed, title: "Offline fixture")
        var changes: [LibraryChange] = [.source(show)]
        for (index, raw) in ["a", "b"].enumerated() {
            changes.append(.entry(try LibraryEntry(
                id: id(raw), kind: .podcastEpisode, sourceID: show.id, title: "Episode \(raw)", summary: "",
                publishedAt: Date(timeIntervalSince1970: 1_600_000_000 + Double(index)), durationSeconds: 600)))
            changes.append(.slot(try QueueSlot(entryID: id(raw), sortKey: Double(index))))
        }
        _ = try await mac.push(changes: changes.enumerated().map {
            PendingLibraryChange(localSeq: UInt64($0.offset + 1), change: $0.element, baseVersion: 0)
        })
        let root = persistentRoot ?? scratch.appendingPathComponent("fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stateURL = root.appendingPathComponent("state.json")
        let ownURL = root.appendingPathComponent("positions.json")
        let files = FileMediaCache(rootURL: root.appendingPathComponent("cache"))
        let cache = GatedMediaCache(files)
        let store = FileLibraryStore(url: stateURL)
        try await PreparedMediaFixture.bootstrap(store, transport: phone)
        let payload = Data((0..<2_000).map { UInt8($0 % 251) })
        let hash = MediaHash.prefix + SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        if seedMedia {
            for raw in ["a", "b"] {
                let incoming = scratch.appendingPathComponent("audio-\(raw)-\(UUID().uuidString).mp4")
                try payload.write(to: incoming)
                let offer = try PreparedMediaFixture.certified(LibraryMediaOffer(
                    entryID: id(raw), revisionID: revisionFor(id(raw)), contentHash: hash,
                    byteCount: Int64(payload.count), mediaType: "audio/mp4", durationSeconds: 600))
                _ = try await PreparedMediaFixture.adopt(into: files, verifiedFile: incoming, for: offer, owner: owner)
            }
        }
        let route = RouteState()
        let markerStore = LibraryCarResumeStore(url: root.appendingPathComponent("marker.json"))
        let testNow = Date()
        let matchingCarDigest = LibraryCarResume.digestCarPort(portUID)
        var probes = 0
        let probeSleep: @MainActor (Duration) async -> Void = { _ in
            probes += 1
            route.onProbe?()
            if probes == routeAfterProbeCount { route.digest = matchingCarDigest }
            await Task.yield()
        }
        let resume = LibraryCarResume(
            store: markerStore, currentCarPortDigest: { route.digest },
            routeObservation: { route.observation }, probeSleep: probeSleep, now: { testNow })
        if let markerTarget, let markerRevision {
            markerStore.save(evidence(at: date, itemID: markerTarget, revisionID: markerRevision, position: markerPosition))
            if seedOwnPosition {
                let record = try DevicePlaybackPosition(deviceID: "phone", entryID: markerTarget, revision: markerRevision,
                                                       positionSeconds: markerPosition, isPlaying: false, epoch: 1)
                LibraryOwnPositionStore(url: ownURL).save(.init(
                    positions: [markerTarget: ObservedPlayback(record: record, serverModifiedAt: date)],
                    unpublished: [markerTarget: (markerPosition, date)]))
            }
        }
        let engine = PlayerFakeEngine(), events = PlayerFakeEvents(), remote = PlayerFakeRemote()
        let player = LibraryPlayer(engine: engine, session: PlayerFakeSession(), nowPlaying: PlayerFakeNowPlaying(),
                                   remoteCommands: remote, sessionEvents: events, tickInterval: .seconds(3600))
        let model = LibraryAppModel(
            transport: UnavailableLibraryTransport(reason: "offline car fixture"), store: FileLibraryStore(url: stateURL),
            deviceID: "phone", mediaCache: cache, preferences: defaults, ownPositionsURL: ownURL,
            now: { testNow })
        let runtime = LibraryRuntime(model: model, player: player, settings: LibrarySettingsStore(defaults: defaults),
                                     pushHandler: RuntimeFakePushHandler(), carResume: resume)
        return Rig(runtime: runtime, remote: remote, player: player, events: events, engine: engine,
                   store: markerStore, resume: resume, route: route, gate: cache)
    }

    private func id(_ raw: String) -> ItemID { try! ItemID(rawValue: raw) }
    private func revisionFor(_ id: ItemID) throws -> RevisionID { try RevisionID(rawValue: "rev-\(id.rawValue)") }
    private func targetRow(_ rig: Rig) throws -> LibraryRow {
        let first = try XCTUnwrap(rig.model.remoteResumeRow)
        return try XCTUnwrap(rig.model.queued.first { $0.id != first.id })
    }
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out waiting for offline resume")
    }

    private func makeRig() -> PlayerRig {
        let engine = PlayerFakeEngine()
        let events = PlayerFakeEvents()
        let store = LibraryCarResumeStore(url: scratch.appendingPathComponent("resume-\(UUID().uuidString).json"))
        let resume = LibraryCarResume(store: store, currentCarPortDigest: { LibraryCarResume.digestCarPort(self.portUID) }, now: { self.date })
        let player = LibraryPlayer(
            engine: engine, session: PlayerFakeSession(), nowPlaying: PlayerFakeNowPlaying(),
            remoteCommands: PlayerFakeRemote(), sessionEvents: events, tickInterval: .seconds(3600))
        player.carResume = resume
        return PlayerRig(player: player, events: events, engine: engine, store: store, resume: resume)
    }

    private func item() -> LibraryPlayer.Item {
        LibraryPlayer.Item(entryID: entry, title: "Synthetic episode", showTitle: "Synthetic show",
                          fileURL: scratch.appendingPathComponent("episode.audio"),
                          cachedRevisionID: revision)
    }

    private func evidence(at recordedAt: Date, item: LibraryPlayer.Item? = nil, position: Double = 12,
                          uid: String? = nil) -> LibraryCarResumeEvidence {
        LibraryCarResumeEvidence(
            ownerDigest: LibraryCarResumeEvidence.digest(owner), entryID: item?.entryID ?? entry,
            revisionID: item?.cachedRevisionID ?? revision,
            carPortDigest: LibraryCarResume.digestCarPort(uid ?? portUID), position: position, recordedAt: recordedAt)
    }

    private func evidence(at recordedAt: Date, itemID: ItemID, revisionID: RevisionID,
                          position: Double) -> LibraryCarResumeEvidence {
        LibraryCarResumeEvidence(ownerDigest: LibraryCarResumeEvidence.digest(owner), entryID: itemID,
                                 revisionID: revisionID, carPortDigest: LibraryCarResume.digestCarPort(portUID),
                                 position: position, recordedAt: recordedAt)
    }
}
