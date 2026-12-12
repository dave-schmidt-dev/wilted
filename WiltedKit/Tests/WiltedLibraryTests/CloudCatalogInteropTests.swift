import CryptoKit
import Foundation
import XCTest
import WiltedDomain
@testable import WiltedLibrary

final class CloudCatalogInteropTests: XCTestCase {
    func testLinuxParakeetPublishesOneRevisionToPhoneAndMacWithVerifiedRanges() async throws {
        let issuerKey = Curve25519.Signing.PrivateKey()
        let macKey = JourneyDeviceKeyStore(deviceID: "mac-fixture-owner")
        let phoneKey = JourneyDeviceKeyStore(deviceID: "ios-fixture-listener")
        let bridge = try CloudOfflineBridge(
            repositoryRoot: repositoryRoot(), issuerPublicKey: issuerKey.publicKey.rawRepresentation,
            macOwnerPublicKey: try macKey.publicKey(), iosListenerPublicKey: try phoneKey.publicKey(),
            cloudJourney: true
        )
        defer { bridge.close() }

        let evidence = try XCTUnwrap(bridge.journeyEvidence)
        XCTAssertTrue(evidence.ready)
        XCTAssertEqual(evidence.journey, "complete")
        XCTAssertEqual(evidence.renderCount, 1)
        XCTAssertEqual(evidence.duplicatePoll, true)
        XCTAssertEqual(evidence.revisionCount, 1)
        XCTAssertEqual(evidence.sourceFetchCount, 1)
        let scope = try XCTUnwrap(evidence.scope)
        let episodeID = try ItemID(rawValue: XCTUnwrap(evidence.episodeID))
        let revisionID = try RevisionID(rawValue: XCTUnwrap(evidence.revisionID))
        let expectedBytes = try XCTUnwrap(evidence.byteCount)
        let expectedDigest = try XCTUnwrap(evidence.sha256)

        let macToken = try Self.issueToken(issuerKey, scope: scope, principal: "wilted-mac-app")
        let macSession = Self.session(key: macKey, token: macToken, transport: bridge)
        try await macSession.enrollDevice(scope: scope, deviceID: phoneKey.deviceID,
                                          publicKey: phoneKey.publicKey(), role: .iosListener)
        let bridgeMetricsAfterEnrollment = bridge.journeyMetrics
        XCTAssertEqual(bridgeMetricsAfterEnrollment.macRequests, 1)
        let phoneToken = try Self.issueToken(issuerKey, scope: scope, principal: "wilted-ios-app")
        let phoneSession = Self.session(key: phoneKey, token: phoneToken, transport: bridge)

        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-cloud-journey-\(UUID().uuidString)", isDirectory: true)
        let phoneStorage = storageRoot.appendingPathComponent("phone", isDirectory: true)
        let macStorage = storageRoot.appendingPathComponent("mac", isDirectory: true)
        try FileManager.default.createDirectory(at: phoneStorage, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: macStorage, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: storageRoot) }

        let phone = CloudDelivery(session: phoneSession, scope: scope, storageDirectory: phoneStorage)
        let mac = CloudDelivery(session: macSession, scope: scope, storageDirectory: macStorage)
        let phoneCatalog = try await phone.refreshCatalog()
        XCTAssertEqual(bridge.journeyMetrics.catalogRequests, 1)
        let phoneRow = try XCTUnwrap(phoneCatalog.entries.first { $0.entryID == episodeID })
        XCTAssertEqual(phoneRow.state, .ready)
        XCTAssertEqual(phoneRow.revisionID, revisionID)
        XCTAssertEqual(phoneRow.revision?.sha256, expectedDigest)
        XCTAssertEqual(phoneRow.revision?.byteCount, Int64(expectedBytes))
        let requestsBeforeDownload = bridge.journeyMetrics.mediaRangeRequests
        XCTAssertEqual(requestsBeforeDownload, 0, "Catalog refresh must not fetch media eagerly.")
        let phoneCachedBefore = try await phone.cachedMedia(entryID: episodeID, revisionID: revisionID)
        XCTAssertNil(phoneCachedBefore)
        XCTAssertEqual(bridge.journeyMetrics.macRequests, bridgeMetricsAfterEnrollment.macRequests,
                       "Mac should only enroll the phone while the phone works offline.")

        let phoneProgress = JourneyTransferProgress()
        let phoneMedia = try await phone.download(entryID: episodeID, revisionID: revisionID) {
            phoneProgress.record($0)
        }
        try Self.assertVerified(phoneMedia, expectedBytes: expectedBytes, expectedDigest: expectedDigest)
        let phoneProgressValues = phoneProgress.values
        XCTAssertFalse(phoneProgressValues.isEmpty)
        XCTAssertEqual(phoneProgressValues.last?.receivedBytes, phoneMedia.byteCount)
        XCTAssertTrue(zip(phoneProgressValues, phoneProgressValues.dropFirst()).allSatisfy { pair in
            pair.0.receivedBytes <= pair.1.receivedBytes && pair.0.totalBytes == pair.1.totalBytes
        })
        let rangesPerClient = Int((Int64(expectedBytes) + CloudMediaTransfer.chunkSize - 1)
                                  / CloudMediaTransfer.chunkSize)
        let metricsAfterPhoneDownload = bridge.journeyMetrics
        XCTAssertEqual(metricsAfterPhoneDownload.mediaRangeRequests, rangesPerClient)
        XCTAssertEqual(metricsAfterPhoneDownload.phoneRequests, 2)

        let pauseTime = Date(timeIntervalSince1970: 1_800_000_000)
        let paused = try DevicePlaybackPosition(
            deviceID: phoneKey.deviceID, entryID: episodeID, revision: revisionID,
            positionSeconds: 7.25, isPlaying: false, epoch: 1, publishedAt: pauseTime
        )
        let savedPause = try await phone.storePlaybackProgress(paused)
        let pendingProgress = try await phone.pendingPlaybackProgress()
        XCTAssertEqual(pendingProgress, [savedPause])
        let reopenedPhone = CloudDelivery(session: phoneSession, scope: scope, storageDirectory: phoneStorage)
        let restoredProgress = try await reopenedPhone.pendingPlaybackProgress()
        XCTAssertEqual(restoredProgress, [savedPause], "The offline pause must survive a phone relaunch.")
        let restoredPause = try XCTUnwrap(restoredProgress.first)
        XCTAssertEqual(bridge.journeyMetrics.macRequests, bridgeMetricsAfterEnrollment.macRequests,
                       "Mac makes no requests after enrolling the phone until handback.")
        XCTAssertEqual(bridge.journeyMetrics.phoneRequests, metricsAfterPhoneDownload.phoneRequests,
                       "The paused checkpoint and relaunch are local-only.")

        let macCatalog = try await mac.refreshCatalog()
        XCTAssertEqual(bridge.journeyMetrics.catalogRequests, 2)
        let macRow = try XCTUnwrap(macCatalog.entries.first { $0.entryID == episodeID })
        XCTAssertEqual(phoneRow, macRow)
        XCTAssertEqual(macRow.state, .ready)
        XCTAssertEqual(macRow.revisionID, revisionID)
        XCTAssertEqual(bridge.journeyMetrics.mediaRangeRequests, 1,
                       "Mac catalog fetch must not fetch media eagerly.")

        let macProgress = JourneyTransferProgress()
        let macMedia = try await mac.download(entryID: episodeID, revisionID: revisionID) {
            macProgress.record($0)
        }
        try Self.assertVerified(macMedia, expectedBytes: expectedBytes, expectedDigest: expectedDigest)
        let macProgressValues = macProgress.values
        XCTAssertFalse(macProgressValues.isEmpty)
        XCTAssertEqual(macProgressValues.last?.receivedBytes, macMedia.byteCount)
        XCTAssertTrue(zip(macProgressValues, macProgressValues.dropFirst()).allSatisfy { pair in
            pair.0.receivedBytes <= pair.1.receivedBytes && pair.0.totalBytes == pair.1.totalBytes
        })
        XCTAssertEqual(phoneMedia.revisionID, macMedia.revisionID)
        XCTAssertEqual(phoneMedia.sha256, macMedia.sha256)
        XCTAssertEqual(phoneMedia.byteCount, macMedia.byteCount)
        let metricsAfterDownloads = bridge.journeyMetrics
        XCTAssertEqual(metricsAfterDownloads.mediaRangeBytes, expectedBytes * 2)
        XCTAssertEqual(metricsAfterDownloads.mediaRangeRequests, rangesPerClient * 2)
        XCTAssertEqual(metricsAfterDownloads.macRequests, 2 + rangesPerClient)

        let handoffServer = InMemoryLibraryServer(writerDeviceID: macKey.deviceID)
        let phoneTransport = InMemoryLibraryTransport(deviceID: phoneKey.deviceID, server: handoffServer)
        let macTransport = InMemoryLibraryTransport(deviceID: macKey.deviceID, server: handoffServer)
        let phoneHandoff = HandoffCoordinator(transport: phoneTransport, deviceID: phoneKey.deviceID,
                                              clock: { pauseTime })
        let written = try await phoneHandoff.publishStoredPositions([.init(
            entryID: episodeID, revision: restoredPause.revisionID,
            positionSeconds: restoredPause.position.positionSeconds, updatedAt: pauseTime
        )
        ])
        XCTAssertEqual(written, [episodeID])
        let observed = try await macTransport.fetchDeviceRecords()
        let publishedPause = try XCTUnwrap(observed.progress.first { $0.record.deviceID == phoneKey.deviceID })
        XCTAssertEqual(publishedPause.record.entryID, episodeID)
        XCTAssertEqual(publishedPause.record.revision, revisionID)
        XCTAssertEqual(publishedPause.record.positionSeconds, 7.25, accuracy: 0.001)
        XCTAssertFalse(publishedPause.record.isPlaying)
        let macTarget = HandoffResolver.resumeTarget(
            observed: observed.progress, localDeviceID: macKey.deviceID,
            localRevision: { $0 == episodeID ? macMedia.revisionID : nil }, now: pauseTime
        )
        guard case let .resume(resume) = macTarget else {
            return XCTFail("Mac must resume the exact verified revision from the phone pause.")
        }
        XCTAssertEqual(resume.entryID, episodeID)
        XCTAssertEqual(resume.revision, macMedia.revisionID)
        XCTAssertEqual(resume.positionSeconds, 7.25, accuracy: 0.001)
        XCTAssertFalse(resume.wasPlaying)
        let wrongLocalRevision = try RevisionID(rawValue: revisionID.rawValue + "-wrong")
        let mismatchTarget = HandoffResolver.resumeTarget(
            observed: observed.progress, localDeviceID: macKey.deviceID,
            localRevision: { $0 == episodeID ? wrongLocalRevision : nil }, now: pauseTime
        )
        XCTAssertEqual(mismatchTarget, .needsMedia(entryID: episodeID, revision: revisionID))

        let intent = try CloudListenerIntent(scope: scope, entryID: episodeID, revisionID: revisionID,
                                             kind: .completed)
        let operationID = try await reopenedPhone.queueIntent(intent)
        XCTAssertEqual(operationID, intent.operationID)
        let deliveredReceipts = try await reopenedPhone.deliverPendingIntents()
        let deliveredReceipt = try XCTUnwrap(deliveredReceipts.first { $0.operationID == operationID })
        XCTAssertEqual(deliveredReceipt.resultCode, "accepted")
        let receiptSnapshot = try await reopenedPhone.refreshReceipts()
        XCTAssertTrue(receiptSnapshot.receipts.contains(deliveredReceipt))
        XCTAssertEqual(receiptSnapshot.highWaterSequence, deliveredReceipt.serverSequence)
        let completedCatalog = try await reopenedPhone.refreshCatalog()
        let completedRow = try XCTUnwrap(completedCatalog.entries.first { $0.entryID == episodeID })
        XCTAssertEqual(completedRow.state, .completed)
        XCTAssertTrue(completedRow.isTombstone)
        XCTAssertNil(completedRow.revision)
        let macCompletedCatalog = try await mac.refreshCatalog()
        let macCompletedRow = try XCTUnwrap(macCompletedCatalog.entries.first { $0.entryID == episodeID })
        XCTAssertEqual(macCompletedRow.state, .completed)
        XCTAssertTrue(macCompletedRow.isTombstone)
        XCTAssertNil(macCompletedRow.revision)
        let completedMacMedia = try await mac.cachedMedia(entryID: episodeID, revisionID: revisionID)
        XCTAssertNil(completedMacMedia)

        let replayStorage = storageRoot.appendingPathComponent("phone-replay", isDirectory: true)
        try FileManager.default.createDirectory(at: replayStorage, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let replayPhone = CloudDelivery(session: phoneSession, scope: scope, storageDirectory: replayStorage)
        _ = try await replayPhone.refreshCatalog()
        let replayOperationID = try await replayPhone.queueIntent(intent)
        XCTAssertEqual(replayOperationID, operationID)
        let replayedReceipts = try await replayPhone.deliverPendingIntents()
        XCTAssertEqual(replayedReceipts.filter { $0.operationID == operationID }, [deliveredReceipt])
        let replaySnapshot = try await replayPhone.refreshReceipts()
        XCTAssertEqual(replaySnapshot.receipts.filter { $0.operationID == operationID }, [deliveredReceipt])
        XCTAssertEqual(replaySnapshot.highWaterSequence, deliveredReceipt.serverSequence)

        print("cloud-journey.passed linuxReady=true journey=complete renderCount=1 duplicatePoll=true revisionCount=1 phoneMacRanges=verified handoff=exact-revision progress=published receipts=durable completion=tombstoned receiptReplay=verified phoneRelaunch=verified")
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func session(key: JourneyDeviceKeyStore, token: String,
                                transport: CloudOfflineBridge) -> CloudSession {
        CloudSession(mode: .synthetic, keyStore: key,
                     identityTokenStore: JourneyIdentityTokenStore(token), transport: transport)
    }

    private static func issueToken(_ key: Curve25519.Signing.PrivateKey,
                                   scope: PreparationAuthorityScope, principal: String) throws -> String {
        let claims = JourneyIdentityClaims(iss: "https://issuer.synthetic.invalid", sub: scope.ownerID,
                                           projectID: scope.projectID, principal: principal,
                                           aud: "wilted-cloud-synthetic-v1",
                                           exp: Int64(Date().timeIntervalSince1970) + 600)
        let segment = base64URL(try CloudWireEncoding.encode(claims))
        let message = Data("wilted-identity-v1.\(segment)".utf8)
        return "v1.\(segment).\(base64URL(try key.signature(for: message)))"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func assertVerified(_ media: CloudCachedMedia, expectedBytes: Int,
                                       expectedDigest: String) throws {
        let bytes = try Data(contentsOf: media.fileURL)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(bytes.count, expectedBytes)
        XCTAssertEqual(digest, expectedDigest)
        XCTAssertEqual(media.byteCount, Int64(expectedBytes))
        XCTAssertEqual(media.sha256, expectedDigest)
        XCTAssertEqual(media.mediaType, "audio/mpeg")
    }
}

private struct JourneyIdentityClaims: Encodable {
    let iss: String
    let sub: String
    let projectID: String
    let principal: String
    let aud: String
    let exp: Int64
}

private final class JourneyDeviceKeyStore: CloudDeviceKeyStore, @unchecked Sendable {
    let deviceID: String
    private let key = Curve25519.Signing.PrivateKey()

    init(deviceID: String) { self.deviceID = deviceID }
    func publicKey() throws -> Data { key.publicKey.rawRepresentation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
}

private final class JourneyIdentityTokenStore: CloudIdentityTokenStore, @unchecked Sendable {
    private let token: String
    init(_ token: String) { self.token = token }
    func loadIdentityToken() throws -> String? { token }
}

private final class JourneyTransferProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [CloudMediaTransferProgress] = []

    func record(_ value: CloudMediaTransferProgress) { lock.withLock { received.append(value) } }
    var values: [CloudMediaTransferProgress] { lock.withLock { received } }
}
