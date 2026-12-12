import AppKit
import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacCloudLarderTests: XCTestCase {
    func testCloudOnlyLarderControlRendersAnExplicitDownloadAction() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "larder-control", title: "Cloud Larder download"
        )
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        let row = try XCTUnwrap(rig.row(entry.entryID))
        XCTAssertEqual(WiltedMacModel.larderGroup(for: row), .available)
        let initialRanges = await rig.transport.mediaRangeRequests()
        XCTAssertTrue(initialRanges.isEmpty)

        let view = WiltedMacLarderView(model: rig.model, paneMode: .side)
        let control = view.nextStepControl(row, group: .available).fixedSize()
        let host = NSHostingView(rootView: control)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize,
                       CGSize(width: WiltedMacLarderView.readyActionSlotWidth, height: 32))
        let bitmap = try WiltedMacHeadless.render(control.padding(24), size: CGSize(width: 112, height: 80))
        XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: bitmap), 4,
                             "the cloud-only row's explicit action occupies and paints its normal Larder slot")
        let source = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        XCTAssertTrue(source.contains("wilted-larder-download-"))
        XCTAssertTrue(source.contains("Download "))

        rig.model.podcastOperationMessage = nil
        rig.model.cloudOperationMessage = "Cloud delivery fixture status"
        rig.model.cloudCatalogMessage = "Cloud catalog fixture status"
        let larderText = try WiltedMacHeadless.recognizedText(
            WiltedMacLarderView(model: rig.model, paneMode: .side),
            size: CGSize(width: 900, height: 700)
        ).joined(separator: " ")
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: "Cloud delivery fixture status", in: larderText), 1,
                       "the active cloud operation renders one shared status line")
        XCTAssertFalse(larderText.contains("Cloud catalog fixture status"),
                       "catalog status must not duplicate the active operation message")
        let larderSource = try WiltedMacHeadless.viewSource("WiltedMacLarderView.swift")
        XCTAssertTrue(larderSource.contains("wilted-cloud-larder-message"))
    }

    func testWaitingProjectionKeepsCloudOnlyAndLocalCollisionOnceAndOmitsActiveCloudRow() async throws {
        let feedURL = URL(string: "https://feeds.example.test/cloud-larder.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let active = try makeWiltedMacCloudEntry(
            feedURL: feedURL, guid: "cloud-active", title: "Active cloud row", order: 10
        )
        let cloudOnly = try makeWiltedMacCloudEntry(
            feedURL: feedURL, guid: "cloud-only", title: "Waiting cloud row", order: 20
        )
        let collision = try makeWiltedMacCloudEntry(
            feedURL: feedURL, guid: "local-collision", title: "Cloud duplicate", order: 30
        )
        let local = try makeWiltedMacLocalCloudCollision(
            feedURL: feedURL, feedID: feedID, guid: "local-collision", title: "Local collision row"
        )
        let rig = try await makeWiltedMacCloudTestRig(
            self, entries: [active, cloudOnly, collision], localEpisodes: [local]
        )
        let localRow = try XCTUnwrap(rig.model.episodes.first { $0.id == local.itemID.rawValue })
        if !rig.model.podcastQueueIDs.contains(localRow.id) { rig.model.podcastQueueIDs.append(localRow.id) }
        XCTAssertNil(rig.row(collision.entryID), "the local ID collision must not create a second cloud row")
        XCTAssertNotNil(rig.row(cloudOnly.entryID), "a different cloud-only row remains supplemental")

        rig.model.downloadEpisode(try XCTUnwrap(rig.row(active.entryID)))
        let downloaded = await WiltedMacHeadless.eventually("active row media") {
            rig.model.cloudCachedMedia[WiltedMacCloudRevisionKey(active.entryID, active.revisionID)] != nil
        }
        XCTAssertTrue(downloaded)
        let backend = WiltedMacScriptedBackend()
        rig.model.installPlaybackBackendForTesting(backend)
        rig.model.playEpisode(try XCTUnwrap(rig.row(active.entryID)))
        await rig.model.waitForPlaybackOperationForTesting()
        XCTAssertEqual(rig.model.currentPodcastEpisodeID, active.entryID.rawValue)

        let waiting = rig.model.larderWaitingEpisodes
        XCTAssertEqual(waiting.filter { $0.id == active.entryID.rawValue }.count, 0,
                       "the row represented by Now Playing must not return to the waiting list")
        XCTAssertEqual(waiting.filter { $0.id == cloudOnly.entryID.rawValue }.count, 1,
                       "a cloud-only row appears once in the real waiting projection")
        XCTAssertEqual(waiting.filter { $0.id == local.itemID.rawValue }.count, 1,
                       "a matching local ID remains one local row, not a duplicate cloud row")
    }

    func testCloudDownloadShowsProgressThenRetryAfterCanceledAndFailedAttempts() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "progress-cancel-retry", title: "Cloud progress row", byteCount: 1_250_000
        )
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        await rig.transport.holdNextMediaAt(startByte: 1_048_576)
        rig.model.downloadEpisode(try XCTUnwrap(rig.row(entry.entryID)))
        let wasHeld = await rig.transport.waitUntilMediaIsHeld()
        XCTAssertTrue(wasHeld, "the second range should pause while the row is downloading")
        guard wasHeld else { return }
        let progressed = await WiltedMacHeadless.eventually("first verified range progress") {
            guard case .downloading(let received, let expected)? = rig.row(entry.entryID)?.downloadState else {
                return false
            }
            return received == 1_048_576 && expected == Int64(entry.audio.count)
        }
        XCTAssertTrue(progressed)
        let progressRow = try XCTUnwrap(rig.row(entry.entryID))
        let larder = WiltedMacLarderView(model: rig.model, paneMode: .side)
        XCTAssertTrue(larder.isActiveEpisode(progressRow))
        XCTAssertTrue(larder.activeStatusLabel(for: progressRow).contains("Downloading"))
        let progressControl = larder.nextStepControl(progressRow, group: .available).fixedSize()
        let progressBitmap = try WiltedMacHeadless.render(
            progressControl.padding(24), size: CGSize(width: 112, height: 80)
        )
        XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: progressBitmap), 4)

        let canceledTask = try XCTUnwrap(rig.model.cloudDownloadTasks[entry.entryID.rawValue])
        rig.model.cancelCloudDownload(entry.entryID.rawValue)
        await rig.transport.releaseHeldMedia()
        await canceledTask.value
        let canceled = await WiltedMacHeadless.eventually("cloud cancellation settled") {
            rig.row(entry.entryID)?.downloadState == .notDownloaded
        }
        XCTAssertTrue(canceled)

        await rig.transport.failMediaAt(startByte: 0)
        rig.model.downloadEpisode(try XCTUnwrap(rig.row(entry.entryID)))
        let failed = await WiltedMacHeadless.eventually("failed transfer exposes retry") {
            rig.row(entry.entryID)?.downloadState == .failed
        }
        XCTAssertTrue(failed)
        let retryControl = WiltedMacLarderView(model: rig.model, paneMode: .side)
            .nextStepControl(try XCTUnwrap(rig.row(entry.entryID)), group: .available).fixedSize()
        let retryHost = NSHostingView(rootView: retryControl)
        retryHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(retryHost.fittingSize,
                       CGSize(width: WiltedMacLarderView.readyActionSlotWidth, height: 32))
        let retryBitmap = try WiltedMacHeadless.render(retryControl.padding(24), size: CGSize(width: 112, height: 80))
        XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: retryBitmap), 4)
        let source = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        XCTAssertTrue(source.contains("wilted-larder-cancel-"))
        XCTAssertTrue(source.contains("wilted-larder-retry-"))
    }
}
