import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltediOS

@MainActor
final class CloudJourneyTests: XCTestCase {
    func testFreshSettingsRefreshAndExplicitDownloadResumeOfflineAfterRelaunch() async throws {
        let rig = try await CloudJourneyRig.make(episodeIDs: ["cloud-journey-phone"])
        defer { rig.tearDown() }

        let entryID = rig.episodeID("cloud-journey-phone")
        XCTAssertEqual(rig.model.cloudPreparationSettingsSummary.phase, .cloudConnected)
        XCTAssertTrue(rig.model.canRefreshCloudPreparationSettings)
        var metrics = await rig.api.metricsSnapshot()
        XCTAssertEqual(metrics.catalogRequests, 1)
        XCTAssertEqual(metrics.mediaRanges, 0, "The fresh catalog does not fetch episode audio.")
        let initialMedia = try await rig.delivery.cachedMedia(
            entryID: entryID, revisionID: rig.revisionID("cloud-journey-phone")
        )
        XCTAssertNil(initialMedia)

        await rig.model.refreshCloudPreparationSettings()
        XCTAssertEqual(rig.model.cloudPreparationSettingsSummary.phase, .cloudConnected,
                       "Only the new owner-bound catalog observation confirms current ownership.")
        metrics = await rig.api.metricsSnapshot()
        XCTAssertEqual(metrics.catalogRequests, 2)
        XCTAssertEqual(metrics.mediaRanges, 0)

        let beforeFailure = metrics
        await rig.api.setOnline(false)
        await rig.model.refreshCloudPreparationSettings()
        XCTAssertEqual(rig.model.cloudPreparationSettingsSummary.phase, .cloudUnverified)
        XCTAssertTrue(rig.model.cloudPreparationSettingsSummary.reason?.contains("Cached feed data") == true)
        XCTAssertTrue(rig.model.canRefreshCloudPreparationSettings)
        let afterFailedRefresh = await rig.api.metricsSnapshot()
        XCTAssertEqual(afterFailedRefresh, beforeFailure,
                       "A failed Settings refresh keeps cached metadata and makes no media request.")

        let cachedAfterOfflineRelaunch = try rig.relaunchModel()
        await cachedAfterOfflineRelaunch.loadLocalState()
        XCTAssertEqual(cachedAfterOfflineRelaunch.cloudPreparationSettingsSummary.phase, .cloudUnverified,
                       "A disk-restored catalog without a fresh observation does not claim current ownership.")
        XCTAssertTrue(cachedAfterOfflineRelaunch.canRefreshCloudPreparationSettings)
        let afterCachedRelaunch = await rig.api.metricsSnapshot()
        XCTAssertEqual(afterCachedRelaunch, beforeFailure,
                       "Restoring the cached catalog makes no cloud request.")

        await rig.api.setOnline(true)
        await cachedAfterOfflineRelaunch.refreshCloudPreparationSettings()
        XCTAssertEqual(cachedAfterOfflineRelaunch.cloudPreparationSettingsSummary.phase, .cloudConnected)
        metrics = await rig.api.metricsSnapshot()
        XCTAssertEqual(metrics.catalogRequests, beforeFailure.catalogRequests + 1)
        XCTAssertEqual(metrics.mediaRanges, 0)

        cachedAfterOfflineRelaunch.startCloudDownload(entryID: entryID)
        try await rig.eventually("the phone adopts explicitly requested verified audio") {
            cachedAfterOfflineRelaunch.media[entryID] == .onPhone
        }
        let cachedValue = try await rig.delivery.cachedMedia(
            entryID: entryID, revisionID: rig.revisionID("cloud-journey-phone")
        )
        let cached = try XCTUnwrap(cachedValue)
        XCTAssertEqual(try Data(contentsOf: cached.fileURL), rig.episodeBytes("cloud-journey-phone"))
        metrics = await rig.api.metricsSnapshot()
        XCTAssertEqual(metrics.mediaRanges, 1, "Only the deliberate Download action requests audio.")
        XCTAssertEqual(cachedAfterOfflineRelaunch.preparedIDs.onPhone, [entryID])

        await rig.api.setOnline(false)
        let player = rig.attachPlayer(to: cachedAfterOfflineRelaunch)
        let row = try XCTUnwrap(cachedAfterOfflineRelaunch.queued.first { $0.id == entryID })
        let playOutcome = await cachedAfterOfflineRelaunch.playCachedWithoutToggling(row)
        XCTAssertTrue(playOutcome.opensNowPlaying)
        let localCache = await rig.cloudCache.cachedEntries()
        XCTAssertEqual(player.item?.fileURL, try XCTUnwrap(localCache[entryID]).url)
        player.seek(to: 24.5)
        player.pause()
        let ownPauseSave = cachedAfterOfflineRelaunch.saveLoadedPositionLocally(24.5)
        await ownPauseSave?.value
        await cachedAfterOfflineRelaunch.waitForHandoff()
        let pause = try XCTUnwrap(cachedAfterOfflineRelaunch.handoffState.ownPositions[entryID]?.record)
        XCTAssertEqual(pause.deviceID, rig.key.deviceID)
        XCTAssertEqual(pause.revision, rig.revisionID("cloud-journey-phone"))
        XCTAssertEqual(pause.positionSeconds, 24.5, accuracy: 0.001)
        XCTAssertFalse(pause.isPlaying)
        XCTAssertNotNil(pause.publishedAt)
        let deliveryBeforeRestart = try XCTUnwrap(cachedAfterOfflineRelaunch.cloudState.delivery)
        let savedBeforeRestart = try await deliveryBeforeRestart.pendingPlaybackProgress()
        XCTAssertEqual(savedBeforeRestart.map(\.position), [pause])

        metrics = await rig.api.metricsSnapshot()
        player.stop()
        let offlineResume = try rig.relaunchModel()
        await offlineResume.loadLocalState()
        XCTAssertEqual(offlineResume.cloudPreparationSettingsSummary.phase, .cloudUnverified)
        XCTAssertEqual(offlineResume.media[entryID], .onPhone)
        XCTAssertEqual(offlineResume.resumeStart(
            for: entryID, cachedRevision: rig.revisionID("cloud-journey-phone")
        ), 24.5, accuracy: 0.001)
        let resumedPlayer = rig.attachPlayer(to: offlineResume)
        let resumedRow = try XCTUnwrap(offlineResume.queued.first { $0.id == entryID })
        let resumedOutcome = await offlineResume.playCachedWithoutToggling(resumedRow)
        XCTAssertTrue(resumedOutcome.opensNowPlaying)
        XCTAssertEqual(resumedPlayer.item?.fileURL, try XCTUnwrap(localCache[entryID]).url)
        XCTAssertEqual(resumedPlayer.position, 24.5, accuracy: 0.001)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(localCache[entryID]).url),
                       rig.episodeBytes("cloud-journey-phone"))
        let resumedDelivery = try XCTUnwrap(offlineResume.cloudState.delivery)
        let resumedProgress = try await resumedDelivery.pendingPlaybackProgress()
        XCTAssertEqual(resumedProgress.map(\.position), [pause])
        let afterOfflinePlayback = await rig.api.metricsSnapshot()
        XCTAssertEqual(afterOfflinePlayback, metrics,
                       "Offline resume uses only the owner- and revision-bound verified local file.")
        XCTAssertEqual(metrics.invalidProofs, 0)
    }
}
