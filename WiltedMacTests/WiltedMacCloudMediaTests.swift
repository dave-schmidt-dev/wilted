import CryptoKit
import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacCloudMediaTests: XCTestCase {
    func testCloudDownloadIsExplicitVerifiedAndDoesNotStartLocalPreparation() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "explicit-download", title: "Explicit cloud download"
        )
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        let initialRanges = await rig.transport.mediaRangeRequests()
        XCTAssertTrue(initialRanges.isEmpty, "catalog refresh must not fetch media")
        let initialRow = try XCTUnwrap(rig.row(entry.entryID))

        rig.model.downloadEpisode(initialRow)
        let finished = await WiltedMacHeadless.eventually("verified cloud download") {
            rig.model.cloudCachedMedia[WiltedMacCloudRevisionKey(entry.entryID, entry.revisionID)] != nil
        }
        XCTAssertTrue(finished)

        let downloadedCache = try await rig.delivery.cachedMedia(entryID: entry.entryID, revisionID: entry.revisionID)
        let cached = try XCTUnwrap(downloadedCache)
        XCTAssertEqual(cached.entryID, entry.entryID)
        XCTAssertEqual(cached.revisionID, entry.revisionID)
        XCTAssertEqual(cached.sha256, entry.sha256)
        XCTAssertEqual(cached.byteCount, Int64(entry.audio.count))
        XCTAssertEqual(try Data(contentsOf: cached.fileURL), entry.audio)
        let downloadedRanges = await rig.transport.mediaRangeRequests()
        XCTAssertEqual(downloadedRanges, ["bytes=0-\(entry.audio.count - 1)"])

        let store = try XCTUnwrap(rig.model.store)
        let producerRow = try await store.podcastEpisode(for: entry.entryID)
        XCTAssertNil(producerRow, "a cloud download stays supplemental and is not a second preparation")
        XCTAssertNil(rig.model.podcastDownloadTasks[entry.entryID.rawValue])
        XCTAssertNil(rig.model.podcastPreparationTasks[entry.entryID.rawValue])
    }

    func testUnchangedRefreshReusesPriorMediaAndRejectsSameSizeDamage() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "unchanged-presentation-cache", title: "Unchanged verified cache"
        )
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        rig.model.downloadEpisode(try XCTUnwrap(rig.row(entry.entryID)))
        let key = WiltedMacCloudRevisionKey(entry.entryID, entry.revisionID)
        let downloaded = await WiltedMacHeadless.eventually("verified cloud download") {
            rig.model.cloudCachedMedia[key] != nil
        }
        XCTAssertTrue(downloaded)
        let prior = try XCTUnwrap(rig.model.cloudCachedMedia[key])
        let rangesBeforeRefresh = await rig.transport.mediaRangeRequests()

        await rig.model.refreshCloudLarder()

        XCTAssertEqual(rig.model.cloudCachedMedia[key], prior)
        XCTAssertTrue(try XCTUnwrap(rig.row(entry.entryID)).isReadyMediaAvailable)
        let rangesAfterRefresh = await rig.transport.mediaRangeRequests()
        XCTAssertEqual(rangesAfterRefresh, rangesBeforeRefresh,
            "an unchanged catalog refresh must not redownload verified media")

        let damaged = Data(repeating: 0x7f, count: entry.audio.count)
        let file = try FileHandle(forWritingTo: prior.fileURL)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: damaged)
        try file.synchronize()
        try file.close()
        await rig.model.refreshCloudLarder()
        XCTAssertNil(rig.model.cloudCachedMedia[key],
            "presentation reuse must fall back to a full hash check after file identity churn")
    }

    func testRevisionChurnDoesNotReusePriorMediaOrDownloadAutomatically() async throws {
        let first = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "presentation-revision-churn", title: "Revision one", byteCount: 24_000
        )
        let second = try first.replacingAudio(Data(repeating: 0x62, count: first.audio.count))
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [first])
        rig.model.downloadEpisode(try XCTUnwrap(rig.row(first.entryID)))
        let firstKey = WiltedMacCloudRevisionKey(first.entryID, first.revisionID)
        let firstDownloaded = await WiltedMacHeadless.eventually("first revision download") {
            rig.model.cloudCachedMedia[firstKey] != nil
        }
        XCTAssertTrue(firstDownloaded)
        let requestsBeforeChurn = await rig.transport.mediaRangeRequests()

        await rig.transport.publish(second)
        await rig.model.refreshCloudLarder()

        let secondKey = WiltedMacCloudRevisionKey(second.entryID, second.revisionID)
        XCTAssertNil(rig.model.cloudCachedMedia[secondKey])
        XCTAssertFalse(try XCTUnwrap(rig.row(second.entryID)).isReadyMediaAvailable)
        let requestsAfterChurn = await rig.transport.mediaRangeRequests()
        XCTAssertEqual(requestsAfterChurn, requestsBeforeChurn,
            "catalog revision churn must not trigger an automatic transfer")

        rig.model.downloadEpisode(try XCTUnwrap(rig.row(second.entryID)))
        let secondDownloaded = await WiltedMacHeadless.eventually("second revision download") {
            rig.model.cloudCachedMedia[secondKey] != nil
        }
        XCTAssertTrue(secondDownloaded)
        let cached = try XCTUnwrap(rig.model.cloudCachedMedia[secondKey])
        XCTAssertEqual(cached.revisionID, second.revisionID)
        XCTAssertEqual(try Data(contentsOf: cached.fileURL), second.audio)
    }

    func testStaleCloudTransferCannotReturnAfterCatalogRevisionChanges() async throws {
        let first = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "stale-transfer", title: "Revision one", byteCount: 1_100_000
        )
        let second = try first.replacingAudio(Data(repeating: 0x72, count: first.audio.count))
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [first])
        let row = try XCTUnwrap(rig.row(first.entryID))
        await rig.transport.holdNextMediaAt(startByte: 0)
        rig.model.downloadEpisode(row)
        let wasHeld = await rig.transport.waitUntilMediaIsHeld()
        XCTAssertTrue(wasHeld, "the transfer should pause inside its first media request")
        guard wasHeld else { return }
        let transfer = try XCTUnwrap(rig.model.cloudDownloadTasks[first.entryID.rawValue])

        await rig.transport.publish(second)
        await rig.model.refreshCloudLarder()
        await rig.transport.releaseHeldMedia()
        await transfer.value

        XCTAssertEqual(rig.model.cloudCatalogSnapshot?.entries.first?.revisionID, second.revisionID)
        XCTAssertNil(rig.model.cloudCachedMedia[WiltedMacCloudRevisionKey(first.entryID, first.revisionID)])
        let oldCache = try await rig.delivery.cachedMedia(entryID: first.entryID, revisionID: first.revisionID)
        let newCache = try await rig.delivery.cachedMedia(entryID: second.entryID, revisionID: second.revisionID)
        XCTAssertNil(oldCache)
        XCTAssertNil(newCache, "the canceled first revision must not install after the snapshot changed")
    }

    func testSameSizeCacheDamageIsRejectedBeforeCloudPlaybackLoadsAudio() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "damaged-cache", title: "Damaged cached audio"
        )
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        let row = try XCTUnwrap(rig.row(entry.entryID))
        rig.model.downloadEpisode(row)
        let finished = await WiltedMacHeadless.eventually("verified cloud download") {
            rig.model.cloudCachedMedia[WiltedMacCloudRevisionKey(entry.entryID, entry.revisionID)] != nil
        }
        XCTAssertTrue(finished)
        let cached = try XCTUnwrap(rig.model.cloudCachedMedia[WiltedMacCloudRevisionKey(entry.entryID, entry.revisionID)])
        let original = try Data(contentsOf: cached.fileURL)
        let damaged = Data(repeating: 0x7f, count: original.count)
        XCTAssertEqual(damaged.count, original.count)
        let file = try FileHandle(forWritingTo: cached.fileURL)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: damaged)
        try file.synchronize()
        try file.close()

        let backend = WiltedMacScriptedBackend()
        rig.model.installPlaybackBackendForTesting(backend)
        rig.model.playEpisode(try XCTUnwrap(rig.row(entry.entryID)))
        await rig.model.waitForPlaybackOperationForTesting()

        XCTAssertEqual(backend.loadCount, 0, "playback must re-verify same-size cache bytes before loading")
        let rejectedCache = try await rig.delivery.cachedMedia(entryID: entry.entryID, revisionID: entry.revisionID)
        XCTAssertNil(rejectedCache)
    }

    func testCloudPlaybackUsesOnlyTheCheckpointForItsExactRevision() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "resume-exact-revision", title: "Exact revision resume"
        )
        let otherRevision = try entry.replacingAudio(Data(repeating: 0x5a, count: entry.audio.count))
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        rig.model.downloadEpisode(try XCTUnwrap(rig.row(entry.entryID)))
        let finished = await WiltedMacHeadless.eventually("verified cloud download") {
            rig.model.cloudCachedMedia[WiltedMacCloudRevisionKey(entry.entryID, entry.revisionID)] != nil
        }
        XCTAssertTrue(finished)

        let olderWrongRevision = try DevicePlaybackPosition(
            deviceID: "phone-fixture", entryID: entry.entryID, revision: otherRevision.revisionID,
            positionSeconds: 9, isPlaying: false, epoch: rig.scope.epoch,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_010)
        )
        let exactRevision = try DevicePlaybackPosition(
            deviceID: "phone-fixture", entryID: entry.entryID, revision: entry.revisionID,
            positionSeconds: 43.25, isPlaying: false, epoch: rig.scope.epoch,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_020)
        )
        let playbackDelivery = try await makeCloudProgressDelivery(
            for: rig, positions: [olderWrongRevision, exactRevision]
        )
        rig.model.cloudDelivery = playbackDelivery

        let backend = WiltedMacScriptedBackend()
        rig.model.installPlaybackBackendForTesting(backend)
        rig.model.playEpisode(try XCTUnwrap(rig.row(entry.entryID)))
        await rig.model.waitForPlaybackOperationForTesting()

        XCTAssertEqual(backend.loadCount, 1)
        XCTAssertEqual(backend.currentTime, exactRevision.positionSeconds, accuracy: 0.001)
    }

}
