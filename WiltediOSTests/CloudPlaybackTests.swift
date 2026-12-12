import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class CloudPlaybackTests: XCTestCase {
    func testAutoContinueStartsNextVerifiedCloudRevisionOffline() async throws {
        let rig = try await CloudJourneyRig.make(episodeIDs: ["cloud-first", "cloud-next"])
        defer { rig.tearDown() }
        let player = rig.attachPlayer()
        let firstID = rig.episodeID("cloud-first")
        let nextID = rig.episodeID("cloud-next")
        for entryID in [firstID, nextID] {
            rig.model.startCloudDownload(entryID: entryID)
            try await rig.eventually("explicit cloud download of \(entryID.rawValue)") {
                rig.model.media[entryID] == .onPhone
            }
        }
        let beforeOffline = await rig.api.metricsSnapshot()
        await rig.api.setOnline(false)
        let firstRow = try XCTUnwrap(rig.model.queued.first { $0.id == firstID })
        let firstStart = await rig.model.playCachedWithoutToggling(firstRow)
        XCTAssertTrue(firstStart.opensNowPlaying)
        rig.engine?.finishNaturally()
        try await rig.eventually("next verified cloud revision to autoplay offline") {
            player.item?.entryID == nextID && player.isPlaying
        }

        let hostInventory = await rig.cloudCache.cachedEntries()
        let nextMedia = try XCTUnwrap(hostInventory[nextID])
        XCTAssertEqual(player.item?.feedbackRevisionID, rig.revisionID("cloud-next"))
        XCTAssertEqual(player.item?.fileURL, nextMedia.url)
        XCTAssertEqual(rig.engine?.loadedURLs.count, 2,
                       "The natural finish loads exactly one eligible successor.")
        try await rig.eventually("offline completion intent to persist") {
            (try? await rig.delivery.pendingIntents().contains {
                $0.entryID == firstID && $0.kind == .completed
            }) ?? false
        }
        let afterOffline = await rig.api.metricsSnapshot()
        XCTAssertEqual(afterOffline.catalogRequests, beforeOffline.catalogRequests)
        XCTAssertEqual(afterOffline.mediaRanges, beforeOffline.mediaRanges)
        XCTAssertEqual(afterOffline.invalidProofs, 0)
    }

    func testCarPlaySiriAndAutoContinueUseOnlyTheCurrentVerifiedOfflineRevision() async throws {
        let rig = try await CloudJourneyRig.make(episodeIDs: ["cloud-a", "cloud-b", "cloud-c"])
        defer { rig.tearDown() }
        let completedID = rig.episodeID("cloud-a")
        let changedID = rig.episodeID("cloud-b")
        let cachedID = rig.episodeID("cloud-c")
        let player = rig.attachPlayer()
        let staleRows = Dictionary(uniqueKeysWithValues: rig.model.queued.map { ($0.id, $0) })

        for raw in ["cloud-a", "cloud-b", "cloud-c"] {
            rig.model.startCloudDownload(entryID: rig.episodeID(raw))
            try await rig.eventually("explicit download of \(raw)") {
                rig.model.media[rig.episodeID(raw)] == .onPhone
            }
        }
        let downloadedMetrics = await rig.api.metricsSnapshot()
        XCTAssertEqual(downloadedMetrics.mediaRanges, 3)

        try await rig.api.setState("completed", rawID: "cloud-a")
        let replacement = try CloudJourneyEpisode(rawID: "cloud-b", bytes: Data(repeating: 17, count: 12_345))
        try await rig.api.replaceEpisode("cloud-b", bytes: replacement.bytes)
        try await rig.refreshCloudLarderUntil {
            rig.model.cloudState.managedItem(completedID)?.state == .completed
                && rig.model.cloudState.managedItem(changedID)?.revisionID == replacement.revision
        }
        XCTAssertFalse(rig.model.cloudSupplementalRows.contains { $0.id == completedID })
        XCTAssertEqual(rig.model.cloudState.managedItem(changedID)?.revisionID, replacement.revision)
        XCTAssertEqual(rig.model.media[changedID], .notPrepared)
        XCTAssertEqual(rig.model.media[cachedID], .onPhone)

        await rig.api.setOnline(false)
        let beforeOffline = await rig.api.metricsSnapshot()
        guard case let .episodes(carRows) = CarEpisodeList.make(model: rig.model, playingID: nil).content else {
            return XCTFail("the still-cached episode must remain available to CarPlay offline")
        }
        XCTAssertEqual(carRows.map(\.id), [cachedID])
        var didOpenNowPlaying = false
        var carFailure: LibraryStartFailure?
        let carOutcome = await CarRowSelection.run(carRows[0].row, model: rig.model,
            openNowPlaying: { didOpenNowPlaying = true }, presentFailure: { carFailure = $0 }, completion: {})
        XCTAssertTrue(carOutcome.opensNowPlaying)
        XCTAssertTrue(didOpenNowPlaying)
        XCTAssertNil(carFailure)
        XCTAssertEqual(player.item?.entryID, cachedID)

        let voice = LibraryVoiceTarget(model: rig.model, player: player)
        let siriCached = await voice.perform(.play(cachedID))
        XCTAssertEqual(siriCached, .done,
                       "Siri uses the same exact-revision cache admission while offline.")
        XCTAssertEqual(player.item?.entryID, cachedID)

        guard let oldCompletedRow = staleRows[completedID], let oldChangedRow = staleRows[changedID] else {
            return XCTFail("both stale rows must have been captured before the revision update")
        }
        let completedCar = await CarRowSelection.run(oldCompletedRow, model: rig.model,
            openNowPlaying: {}, presentFailure: { carFailure = $0 }, completion: {})
        XCTAssertFalse(completedCar.opensNowPlaying, "A completed tombstone rejects a retained CarPlay row.")
        let siriCompleted = await voice.perform(.play(completedID))
        XCTAssertEqual(siriCompleted, .failed)
        let changedCar = await CarRowSelection.run(oldChangedRow, model: rig.model,
            openNowPlaying: {}, presentFailure: { carFailure = $0 }, completion: {})
        XCTAssertFalse(changedCar.opensNowPlaying, "Changed revision bytes cannot reuse the old cache proof.")
        let siriChanged = await voice.perform(.play(changedID))
        XCTAssertEqual(siriChanged, .failed)

        let loadsBeforeEOF = rig.engine?.loadedURLs ?? []
        rig.engine?.finishNaturally()
        try await rig.eventually("offline completion to stay in the durable local outbox") {
            (try? await rig.delivery.pendingIntents().contains {
                $0.entryID == cachedID && $0.kind == .completed
            }) ?? false
        }
        XCTAssertEqual(player.status, .ended)
        XCTAssertEqual(player.item?.entryID, cachedID,
                       "Natural completion retains its terminal item while denied successors stay unloaded.")
        XCTAssertEqual(rig.engine?.loadedURLs, loadsBeforeEOF,
                       "Auto-continue must not load a tombstone or a changed, uncached revision.")
        XCTAssertFalse(player.isPlaying)
        if let retained = player.item { XCTAssertEqual(retained.entryID, cachedID) }
        let afterOffline = await rig.api.metricsSnapshot()
        XCTAssertEqual(afterOffline.catalogRequests, beforeOffline.catalogRequests)
        XCTAssertEqual(afterOffline.mediaRanges, beforeOffline.mediaRanges,
                       "Offline playback and auto-continue never request audio bytes.")
        XCTAssertEqual(afterOffline.invalidProofs, 0)
    }

    func testMixedLocalAndCloudRetryKeepsPauseAndDoesNotRebindCloudRevision() async throws {
        let rig = try await CloudJourneyRig.make(episodeIDs: ["cloud-stale", "cloud-missing"])
        defer { rig.tearDown() }

        let localID = rig.episodeID("ordinary-local")
        let localRevision = try RevisionID(rawValue: "ordinary-local-revision")
        try await rig.publishStaleMacRows([localID.rawValue])
        await rig.model.refresh()
        XCTAssertNotNil(rig.model.decisionContent.entries[localID])

        let localBytes = Data(repeating: 9, count: 2_048)
        let localFile = rig.root.appendingPathComponent("ordinary-local-audio.m4a")
        try localBytes.write(to: localFile)
        let localOffer = try PreparedMediaFixture.certified(LibraryMediaOffer(
            entryID: localID, revisionID: localRevision,
            contentHash: PreparedMediaFixture.hash(localBytes), byteCount: Int64(localBytes.count),
            mediaType: "audio/mp4", durationSeconds: 60))
        _ = try await PreparedMediaFixture.adopt(
            into: rig.model.mediaCache, verifiedFile: localFile, for: localOffer, owner: rig.ownerToken)
        await rig.model.refreshMediaFromCache()

        let oldMacPosition = try DevicePlaybackPosition(
            deviceID: "fixture-mac", entryID: localID, revision: localRevision,
            positionSeconds: 8, isPlaying: false, epoch: 7,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let macTransport = InMemoryLibraryTransport(
            deviceID: "fixture-mac", server: rig.server, verifiedOwnerToken: rig.ownerToken)
        try await macTransport.publish(oldMacPosition, as: .progress)
        await rig.model.refresh()
        let staleRecords = try await rig.phoneTransport.fetchDeviceRecords(entries: [localID])
        XCTAssertEqual(staleRecords.progress.first?.record.positionSeconds, 8)

        let staleCloudID = rig.episodeID("cloud-stale")
        let missingCloudID = rig.episodeID("cloud-missing")
        let staleCloudRevision = rig.revisionID("cloud-stale")
        let missingCloudRevision = rig.revisionID("cloud-missing")
        let cloudSavedAt = Date(timeIntervalSince1970: 1_700_000_100)
        for (entryID, revision, position) in [
            (staleCloudID, staleCloudRevision, 31.0),
            (missingCloudID, missingCloudRevision, 37.0),
        ] {
            let checkpoint = try DevicePlaybackPosition(
                deviceID: rig.key.deviceID, entryID: entryID, revision: revision,
                positionSeconds: position, isPlaying: false, epoch: 1, publishedAt: cloudSavedAt)
            try await rig.delivery.storePlaybackProgress(checkpoint)
            rig.model.handoffState.ownPositions[entryID] = ObservedPlayback(
                record: checkpoint, serverModifiedAt: cloudSavedAt)
            rig.model.handoffState.unpublished[entryID] = (position, cloudSavedAt)
        }

        let replacement = try CloudJourneyEpisode(
            rawID: "cloud-stale", bytes: Data(repeating: 21, count: 12_345))
        try await rig.api.replaceEpisode("cloud-stale", bytes: replacement.bytes)
        try await rig.refreshCloudLarderUntil {
            rig.model.cloudState.managedItem(staleCloudID)?.revisionID == replacement.revision
        }
        let catalog = try XCTUnwrap(rig.model.cloudState.catalog)
        rig.model.cloudState.catalog = CloudCatalogSnapshot(
            scope: catalog.scope,
            entries: catalog.entries.filter { $0.entryID != missingCloudID },
            cursor: catalog.cursor,
            resetRequired: true)

        let mismatchedBytes = Data(repeating: 4, count: 1_024)
        let mismatchedRevision = try RevisionID(rawValue: "stale-local-copy")
        let mismatchedFile = rig.root.appendingPathComponent("old-local-cloud-copy.m4a")
        try mismatchedBytes.write(to: mismatchedFile)
        let mismatchedOffer = try PreparedMediaFixture.certified(LibraryMediaOffer(
            entryID: missingCloudID, revisionID: mismatchedRevision,
            contentHash: PreparedMediaFixture.hash(mismatchedBytes), byteCount: Int64(mismatchedBytes.count),
            mediaType: "audio/mp4", durationSeconds: 60))
        _ = try await PreparedMediaFixture.adopt(
            into: rig.model.mediaCache, verifiedFile: mismatchedFile,
            for: mismatchedOffer, owner: rig.ownerToken)

        let savedAt = Date().addingTimeInterval(1)
        let previousPhonePosition = try DevicePlaybackPosition(
            deviceID: rig.key.deviceID, entryID: localID, revision: localRevision,
            positionSeconds: 5, isPlaying: false, epoch: 7,
            publishedAt: savedAt.addingTimeInterval(-60))
        rig.model.handoffState.ownPositions[localID] = ObservedPlayback(
            record: previousPhonePosition, serverModifiedAt: savedAt.addingTimeInterval(-60))
        rig.model.handoffState.unpublished[localID] = (42, savedAt)

        await rig.model.updateContinuation(from: staleRecords)

        XCTAssertEqual(rig.model.handoffState.ownPositions[localID]?.record.positionSeconds, 42,
                       "a late older Mac read cannot replace the Local offline pause")
        XCTAssertEqual(rig.model.handoffState.ownPositions[localID]?.record.revision, localRevision)
        XCTAssertEqual(rig.model.resumeStart(for: localID, cachedRevision: localRevision), 42)
        XCTAssertNil(rig.model.handoffState.unpublished[localID], "the eligible Local save was published")
        XCTAssertEqual(rig.model.handoffState.unpublished[staleCloudID]?.position, 31,
                       "a replacement revision leaves its old cloud checkpoint pending")
        XCTAssertEqual(rig.model.handoffState.unpublished[missingCloudID]?.position, 37,
                       "a catalog-reset omission is not treated as a Local media row")
        XCTAssertEqual(rig.model.handoffState.ownPositions[staleCloudID]?.record.revision, staleCloudRevision,
                       "cloud-only replay never relabels a saved revision")
        XCTAssertNil(rig.model.cloudState.managedItem(missingCloudID))

        let published = try await rig.phoneTransport.fetchDeviceRecords(entries: [localID, staleCloudID, missingCloudID])
        XCTAssertEqual(published.progress.first { $0.record.deviceID == rig.key.deviceID }?.record.positionSeconds, 42)
        XCTAssertNil(published.progress.first {
            $0.record.deviceID == rig.key.deviceID && $0.record.entryID == staleCloudID
        }, "a replaced cloud revision is not relabeled for handoff")
        XCTAssertNil(published.progress.first {
            $0.record.deviceID == rig.key.deviceID && $0.record.entryID == missingCloudID
        }, "a reset-window cloud row cannot publish against a mismatched same-ID Local cache file")
        let cloudCheckpoints = try await rig.delivery.pendingPlaybackProgress()
        XCTAssertTrue(cloudCheckpoints.contains { $0.entryID == staleCloudID && $0.revisionID == staleCloudRevision })
        XCTAssertTrue(cloudCheckpoints.contains { $0.entryID == missingCloudID && $0.revisionID == missingCloudRevision })
    }
}

@MainActor
extension CloudJourneyRig {
    func refreshCloudLarderUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        await model.refreshCloudLarder()
        try await eventually("cloud catalog refresh to settle") {
            !model.cloudState.refreshing && condition()
        }
    }
}
