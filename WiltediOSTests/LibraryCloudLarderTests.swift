import Foundation
import SwiftUI
import UIKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryCloudLarderTests: XCTestCase {
    override func setUp() async throws {
        await HostedAccessibility.prepare()
    }

    func testCloudLarderRowRendersDownloadAndNeutralPendingStatus() throws {
        let row = makeRow()
        var actions: [LibraryMediaAction] = []
        let content = LibraryRowView(
            row: row, media: .available,
            onMedia: { actions.append($0) }, canRequestAudio: true,
            decisionStatus: .pendingOnCloud, deviceKind: "iPhone"
        )

        let capture = try PhoneLayoutCapture(content, width: 390, scheme: .light)
        XCTAssertNotNil(capture.image.cgImage)
        XCTAssertTrue(capture.text.joined(separator: " ").contains("Waiting for cloud confirmation"),
                      "the cloud decision status is visible in the rendered Larder row")
        let attachment = XCTAttachment(image: capture.image)
        attachment.name = "cloud-larder-download-pending"
        attachment.lifetime = .keepAlways
        add(attachment)

        let hosted = HostedView(content)
        let download = try XCTUnwrap(hosted.element("wilted-library-media-get-cloud-fixture"))
        XCTAssertTrue(download.isButton)
        XCTAssertEqual(download.label, "Download")
        XCTAssertGreaterThanOrEqual(download.frame.width, 43.999)
        XCTAssertGreaterThanOrEqual(download.frame.height, 43.999)
        XCTAssertTrue(download.activate())
        XCTAssertEqual(actions, [.request], "the cloud row starts only an explicit download")
        XCTAssertTrue(hosted.elements().contains { $0.label == "Waiting for cloud confirmation" })
    }

    func testRowDownloadControlRespectsItsPerRowAdmission() throws {
        let row = makeRow()
        let allowed = HostedView(LibraryEpisodeActions(row: row, media: .available, canRequestAudio: true))
        XCTAssertNotNil(allowed.element("wilted-library-media-get-cloud-fixture"))

        let denied = HostedView(LibraryEpisodeActions(row: row, media: .available, canRequestAudio: false))
        XCTAssertNil(denied.element("wilted-library-media-get-cloud-fixture"))
    }

    func testCloudLarderStatusRendersOfflineNoticeAndRefreshProgress() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-cloud-status-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try PreparationAuthorityScope(ownerID: "synthetic-owner", projectID: "fixture-project",
            producerID: "fixture-mac", feedID: "fixture-feed", epoch: 0)
        let session = CloudSession(mode: .local, keyStore: LibraryCloudNoopKeyStore(),
            identityTokenStore: LibraryCloudNoIdentityStore(), transport: LibraryCloudCountingTransport())
        let delivery = CloudDelivery(session: session, scope: scope, storageDirectory: root)
        let state = LibraryCloudState(delivery: delivery,
            ownerBinding: LibraryCloudOwnerBinding(libraryOwnerToken: "verified-library-owner", scope: scope),
            mediaCache: FileMediaCache(rootURL: root.appendingPathComponent("host-cache")),
            storeURL: root.appendingPathComponent("cloud-state.json"))
        state.notice = "Cloud episodes are offline. Pull to refresh when you are connected."

        let offline = try PhoneLayoutCapture(List {
            LibraryCloudStatusSection(state: state)
        }, width: 390, scheme: .light)
        XCTAssertNotNil(offline.image.cgImage)
        let offlineHosted = HostedView(List { LibraryCloudStatusSection(state: state) })
        let status = try XCTUnwrap(offlineHosted.element("wilted-library-cloud-status"))
        XCTAssertTrue(status.label?.contains("Cloud episodes are offline") == true)
        XCTAssertNil(offlineHosted.element("wilted-library-cloud-progress"))

        state.notice = nil
        state.refreshing = true
        let refreshing = HostedView(List { LibraryCloudStatusSection(state: state) })
        XCTAssertNotNil(refreshing.element("wilted-library-cloud-progress"))
        XCTAssertTrue(refreshing.elements().contains { $0.label?.contains("Refreshing cloud episodes") == true })
        XCTAssertNil(HostedView(List { LibraryCloudStatusSection(state: state, suppressed: true) })
            .element("wilted-library-cloud-progress"), "an existing sync banner remains the single status")

        let localState = LibraryCloudState(delivery: nil, ownerBinding: nil, mediaCache: nil,
            storeURL: root.appendingPathComponent("local-state.json"))
        localState.notice = "Not shown in Local mode"
        XCTAssertNil(HostedView(List { LibraryCloudStatusSection(state: localState) })
            .element("wilted-library-cloud-status"))
    }

    private func makeRow() -> LibraryRow {
        LibraryRow(
            id: try! ItemID(rawValue: "cloud-fixture"), title: "A prepared cloud episode",
            showTitle: "Synthetic Show", durationText: "10:00", durationSeconds: 600,
            removal: .none, publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            removalText: nil, checkpointText: nil, kind: .podcastEpisode,
            memberIDs: [try! ItemID(rawValue: "cloud-fixture")], hasPreparedMedia: true
        )
    }
}
