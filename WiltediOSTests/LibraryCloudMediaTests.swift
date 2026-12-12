import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryCloudMediaTests: XCTestCase {
    func testExplicitCloudDownloadJobResumesOnlyForItsBoundOwnerAndScope() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-cloud-media-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = LibraryCloudDownloadStore(url: scratch.appendingPathComponent("jobs.json"))
        let entryID = try ItemID(rawValue: "cloud-job-fixture")
        let revisionID = try RevisionID(rawValue: "cloud-revision-fixture")
        let scopeKey = "scope-fixture-a"
        let job = LibraryCloudDownloadJob(entryID: entryID, revisionID: revisionID,
            scopeKey: scopeKey, requestedAt: Date(timeIntervalSince1970: 1_700_000_000))

        try store.save(jobs: [job], ownerToken: "library-owner-a", scopeKey: scopeKey)
        let relaunched = LibraryCloudDownloadStore(url: store.url)
        guard case let .saved(saved) = relaunched.load(ownerToken: "library-owner-a", scopeKey: scopeKey) else {
            return XCTFail("the explicit job should resume after relaunch for its original owner")
        }
        XCTAssertEqual(saved.jobs, [job])
        XCTAssertEqual(relaunched.load(ownerToken: "library-owner-b", scopeKey: scopeKey), .unreadable,
                       "switching the verified library owner cannot inherit the previous queue")
        XCTAssertEqual(relaunched.load(ownerToken: "library-owner-a", scopeKey: "scope-fixture-b"), .unreadable,
                       "a different synthetic scope cannot inherit the previous queue")
    }

    func testSameDeliveryObjectDoesNotCrossTheExplicitOwnerBinding() throws {
        let scope = try PreparationAuthorityScope(ownerID: "synthetic-owner", projectID: "fixture-project",
            producerID: "fixture-mac", feedID: "fixture-feed", epoch: 0)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-cloud-owner-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let session = CloudSession(mode: .local, keyStore: LibraryCloudNoopKeyStore(),
            identityTokenStore: LibraryCloudNoIdentityStore(), transport: LibraryCloudCountingTransport())
        let delivery = CloudDelivery(session: session, scope: scope, storageDirectory: scratch)
        let binding = LibraryCloudOwnerBinding(libraryOwnerToken: "verified-library-owner-a", scope: scope)
        let hostCache = FileMediaCache(rootURL: scratch.appendingPathComponent("host-cache"))
        let state = LibraryCloudState(delivery: delivery, ownerBinding: binding, mediaCache: hostCache,
            storeURL: scratch.appendingPathComponent("host-jobs.json"))

        XCTAssertTrue(state.isBound(to: "verified-library-owner-a", delivery: delivery))
        XCTAssertFalse(state.isBound(to: "verified-library-owner-b", delivery: delivery),
                       "the same delivery object cannot transfer its scoped cache to another CloudKit owner")
        XCTAssertNotEqual(binding.libraryOwnerToken, scope.ownerID,
                          "library ownership and synthetic cloud authority are separate identifiers")
    }

    func testPendingHandoffReplayKeepsItsExactOwnerAndRevision() throws {
        let entryID = try ItemID(rawValue: "cloud-position-fixture")
        let oldRevision = try RevisionID(rawValue: "cloud-revision-old")
        let newRevision = try RevisionID(rawValue: "cloud-revision-new")
        let savedAt = Date(timeIntervalSince1970: 1_700_000_100)
        let record = try DevicePlaybackPosition(deviceID: "phone-fixture", entryID: entryID,
            revision: oldRevision, positionSeconds: 137, isPlaying: false, epoch: 4, publishedAt: savedAt)
        let observed = ObservedPlayback(record: record, serverModifiedAt: savedAt)
        let pending = (position: 137.0, savedAt: savedAt)

        let replay = try XCTUnwrap(LibraryPendingPlaybackReplay.storedPosition(
            entryID: entryID, pending: pending, observed: observed,
            deviceID: "phone-fixture", currentRevision: oldRevision))
        XCTAssertEqual(replay.revision, oldRevision)
        XCTAssertEqual(replay.positionSeconds, 137)
        XCTAssertNil(LibraryPendingPlaybackReplay.storedPosition(
            entryID: entryID, pending: pending, observed: observed,
            deviceID: "phone-fixture", currentRevision: newRevision),
            "catalog revision churn must omit a saved position rather than relabel it")
        XCTAssertNil(LibraryPendingPlaybackReplay.storedPosition(
            entryID: entryID, pending: pending, observed: observed,
            deviceID: "another-phone", currentRevision: oldRevision),
            "a saved position from another device owner is never replayed")

        XCTAssertTrue(LibraryPendingPlaybackReplay.isResolved(
            record, by: LibraryDeviceRecords(progress: [observed])))
        let wrongOwner = try DevicePlaybackPosition(deviceID: "another-phone", entryID: entryID,
            revision: oldRevision, positionSeconds: 137, isPlaying: false, epoch: 4, publishedAt: savedAt)
        XCTAssertFalse(LibraryPendingPlaybackReplay.isResolved(
            record, by: LibraryDeviceRecords(progress: [ObservedPlayback(record: wrongOwner, serverModifiedAt: savedAt)])))
    }

    func testCloudCompletionDoesNotExposeLocalRestoreAction() throws {
        let entryID = try ItemID(rawValue: "cloud-completed-fixture")
        XCTAssertNil(LibraryCloudState.localCompletionRestoreTarget(entryID, cloudOnly: true))
        XCTAssertEqual(LibraryCloudState.localCompletionRestoreTarget(entryID, cloudOnly: false), entryID,
                       "Mac-owned rows keep their existing local restore action")
    }

    func testCloudCheckpointAcknowledgementRequiresTheExactPositionAndScope() throws {
        let scope = try PreparationAuthorityScope(ownerID: "synthetic-owner", projectID: "fixture-project",
            producerID: "fixture-mac", feedID: "fixture-feed", epoch: 2)
        let otherScope = try PreparationAuthorityScope(ownerID: "synthetic-owner", projectID: "fixture-project",
            producerID: "fixture-mac", feedID: "fixture-feed", epoch: 3)
        let entryID = try ItemID(rawValue: "cloud-checkpoint-fixture")
        let revisionID = try RevisionID(rawValue: "cloud-checkpoint-revision")
        let at = Date(timeIntervalSince1970: 1_700_000_200)
        let position = try DevicePlaybackPosition(deviceID: "phone-fixture", entryID: entryID,
            revision: revisionID, positionSeconds: 214, isPlaying: false, epoch: 2, publishedAt: at)
        let checkpoint = try CloudPlaybackProgress(scope: scope, position: position)

        XCTAssertTrue(LibraryPendingPlaybackReplay.isExactCloudCheckpoint(
            checkpoint, scope: scope, position: position))
        XCTAssertFalse(LibraryPendingPlaybackReplay.isExactCloudCheckpoint(
            checkpoint, scope: otherScope, position: position))
        let newerPosition = try DevicePlaybackPosition(deviceID: "phone-fixture", entryID: entryID,
            revision: revisionID, positionSeconds: 215, isPlaying: false, epoch: 2, publishedAt: at)
        XCTAssertFalse(LibraryPendingPlaybackReplay.isExactCloudCheckpoint(
            checkpoint, scope: scope, position: newerPosition),
            "a stale acknowledgement cannot retire a newer saved playhead")
    }
}
