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
        let scope = try XCTUnwrap(evidence.scope)
        XCTAssertEqual(evidence.journey, "awaiting-activation")
        XCTAssertEqual(scope.epoch, 0)
        XCTAssertEqual(evidence.catalogEmpty, true)
        XCTAssertEqual(evidence.renderCount, 0)
        XCTAssertEqual(evidence.revisionCount, 0)

        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-authority-test-cloud-journey-\(UUID().uuidString)", isDirectory: true)
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: storageRoot)
        defer { try? FileManager.default.removeItem(at: storageRoot) }
        let libraryURL = storageRoot.appendingPathComponent("library.sqlite")
        try Data("synthetic Local library binding".utf8).write(to: libraryURL)
        let journal = try PreparationAuthorityJournalStore(libraryURL: libraryURL, feedID: scope.feedID,
                                                           environment: environment)

        let macToken = try Self.issueToken(issuerKey, scope: scope, principal: "wilted-mac-app")
        let macSession = Self.session(key: macKey, token: macToken, transport: bridge)
        let localMacSession = CloudSession(
            mode: .local, keyStore: macKey, identityTokenStore: JourneyIdentityTokenStore(macToken),
            transport: bridge
        )
        let localPhoneSession = CloudSession(
            mode: .local, keyStore: phoneKey, identityTokenStore: JourneyIdentityTokenStore("unused-local-token"),
            transport: bridge
        )
        let localStatus = try PreparationAuthorityRequest(operation: .status, scope: scope)
        do {
            _ = try await localMacSession.send(localStatus)
            XCTFail("Local Mac sessions must not send authority requests")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .disabledInLocalMode)
        }
        do {
            _ = try await localPhoneSession.send(localStatus)
            XCTFail("Local phone sessions must not send authority requests")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .disabledInLocalMode)
        }
        XCTAssertEqual(bridge.journeyMetrics.macRequests, 0)
        XCTAssertEqual(bridge.journeyMetrics.phoneRequests, 0)
        let localTrafficNone = bridge.journeyMetrics.macRequests == 0
            && bridge.journeyMetrics.phoneRequests == 0
        let localStartVerified = evidence.ready && scope.epoch == 0 && evidence.journey == "awaiting-activation"
            && evidence.catalogEmpty == true && evidence.renderCount == 0 && evidence.revisionCount == 0

        let initialStatus = try await macSession.send(localStatus)
        XCTAssertEqual(initialStatus.state.phase, .local)
        let localCoordinator = PreparationAuthorityCoordinator(journal: journal, transport: macSession)
        try await localCoordinator.requireLocalAdmission()
        try await macSession.enrollDevice(scope: scope, deviceID: phoneKey.deviceID,
                                          publicKey: phoneKey.publicKey(), role: .iosListener)
        let phoneToken = try Self.issueToken(issuerKey, scope: scope, principal: "wilted-ios-app")
        let phoneSession = Self.session(key: phoneKey, token: phoneToken, transport: bridge)
        XCTAssertEqual(bridge.journeyMetrics.macRequests, 2)
        let ownerEnrollmentVerified = bridge.journeyMetrics.macRequests == 2
            && bridge.journeyMetrics.phoneRequests == 0

        let snapshot = try Self.consentedEmptySnapshot(scope: scope)
        XCTAssertEqual(snapshot.recordCount, 2)
        XCTAssertTrue(snapshot.records.allSatisfy { $0.kind != .episode })
        let consentedPolicy = try XCTUnwrap(snapshot.records.first(where: { $0.kind == .policy })?.policy)
        let consentedSnapshotVerified = snapshot.recordCount == 2 && consentedPolicy.autoKeep
            && consentedPolicy.autoDownload && consentedPolicy.autoPrepare && consentedPolicy.keptLimit == 50
            && consentedPolicy.removeAds && consentedPolicy.timezone == "UTC"
            && consentedPolicy.adFree == false && consentedPolicy.removeSelfPromotion == false
            && consentedPolicy.cloudLabellingApproved == true
            && consentedPolicy.cloudLabelProvider == "fixture"
            && consentedPolicy.offPeakStartMinute == 13 * 60 + 30
            && consentedPolicy.offPeakEndMinute == 15 * 60
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: macSession)
        let activeScope = try await coordinator.beginOptIn(
            snapshot: snapshot, drainLocalWork: {}, captureStableSnapshot: { snapshot }
        )
        XCTAssertEqual(activeScope.epoch, 1)
        let activation = try await coordinator.confirmCloudAuthority()
        XCTAssertEqual(activation.snapshotDigest, try snapshot.rebinding(to: activeScope).digest)
        XCTAssertEqual(activation.scope, activeScope)
        XCTAssertEqual(activation.phase, .activeCloud)
        let activationVerified = activation.scope == activeScope && activation.phase == .activeCloud

        let macRequestsBeforePreparation = bridge.journeyMetrics.macRequests
        let prepared = try bridge.prepareAfterActivation()
        XCTAssertEqual(prepared.scope, activeScope)
        XCTAssertEqual(prepared.journey, "prepared")
        XCTAssertEqual(prepared.catalogEmpty, false)
        XCTAssertEqual(prepared.renderCount, 1)
        XCTAssertEqual(prepared.duplicatePoll, true)
        XCTAssertEqual(prepared.revisionCount, 1)
        XCTAssertEqual(prepared.sourceFetchCount, 1)
        XCTAssertEqual(prepared.feedFetchCount, 4,
                       "Two duplicate-poll pairs must each fetch the one feed twice.")
        XCTAssertEqual(bridge.journeyMetrics.macRequests, macRequestsBeforePreparation,
                       "Mac stays inactive while the fake clock and Linux worker advance.")
        let schedulerAfterActivationVerified = prepared.scope == activeScope && prepared.journey == "prepared"
            && prepared.catalogEmpty == false && prepared.renderCount == 1
            && prepared.revisionCount == 1 && prepared.sourceFetchCount == 1
            && prepared.duplicatePoll == true && prepared.feedFetchCount == 4
            && bridge.journeyMetrics.macRequests == macRequestsBeforePreparation
        let episodeID = try ItemID(rawValue: XCTUnwrap(prepared.episodeID))
        let revisionID = try RevisionID(rawValue: XCTUnwrap(prepared.revisionID))
        let expectedBytes = try XCTUnwrap(prepared.byteCount)
        let expectedDigest = try XCTUnwrap(prepared.sha256)

        let phoneStorage = storageRoot.appendingPathComponent("phone", isDirectory: true)
        let macStorage = storageRoot.appendingPathComponent("mac", isDirectory: true)
        try FileManager.default.createDirectory(at: phoneStorage, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: macStorage, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])

        let phone = CloudDelivery(session: phoneSession, scope: activeScope, storageDirectory: phoneStorage)
        let mac = CloudDelivery(session: macSession, scope: activeScope, storageDirectory: macStorage)
        let phoneCatalog = try await phone.refreshCatalog()
        XCTAssertEqual(bridge.journeyMetrics.catalogRequests, 1)
        let phoneRow = try XCTUnwrap(phoneCatalog.entries.first { $0.entryID == episodeID })
        XCTAssertEqual(phoneRow.state, .ready)
        XCTAssertEqual(phoneRow.revisionID, revisionID)
        XCTAssertEqual(phoneRow.revision?.sha256, expectedDigest)
        XCTAssertEqual(phoneRow.revision?.byteCount, Int64(expectedBytes))
        let requestsBeforeDownload = bridge.journeyMetrics.mediaRangeRequests
        let phoneCachedBefore = try await phone.cachedMedia(entryID: episodeID, revisionID: revisionID)
        let phoneCatalogDidNotFetchMedia = requestsBeforeDownload == 0 && phoneCachedBefore == nil
        XCTAssertTrue(phoneCatalogDidNotFetchMedia, "Catalog refresh must not fetch media eagerly.")
        XCTAssertEqual(bridge.journeyMetrics.macRequests, macRequestsBeforePreparation,
                       "Mac should only enroll the phone while the phone works offline.")

        let phoneProgress = JourneyTransferProgress()
        let phoneMedia = try await phone.download(entryID: episodeID, revisionID: revisionID) {
            phoneProgress.record($0)
        }
        try Self.assertVerified(phoneMedia, expectedBytes: expectedBytes, expectedDigest: expectedDigest)
        let phoneProgressValues = phoneProgress.values
        let phoneProgressPublished = !phoneProgressValues.isEmpty
            && phoneProgressValues.last?.receivedBytes == phoneMedia.byteCount
        XCTAssertTrue(phoneProgressPublished)
        let phoneProgressMonotonic = zip(phoneProgressValues, phoneProgressValues.dropFirst()).allSatisfy { pair in
            pair.0.receivedBytes <= pair.1.receivedBytes && pair.0.totalBytes == pair.1.totalBytes
        }
        XCTAssertTrue(phoneProgressMonotonic)
        let rangesPerClient = Int((Int64(expectedBytes) + CloudMediaTransfer.chunkSize - 1)
                                  / CloudMediaTransfer.chunkSize)
        let metricsAfterPhoneDownload = bridge.journeyMetrics
        let phoneMediaRangeCountMatches = metricsAfterPhoneDownload.mediaRangeRequests == rangesPerClient
        XCTAssertTrue(phoneMediaRangeCountMatches)
        let phoneRequestsMatchTransfer = metricsAfterPhoneDownload.phoneRequests == 1 + rangesPerClient
        XCTAssertTrue(phoneRequestsMatchTransfer)
        let explicitPhoneTransferVerified = phoneMedia.revisionID == revisionID
            && phoneMedia.sha256 == expectedDigest && phoneMedia.byteCount == expectedBytes
            && phoneCatalogDidNotFetchMedia && phoneMediaRangeCountMatches && phoneRequestsMatchTransfer
            && metricsAfterPhoneDownload.mediaRangeBytes == expectedBytes

        let pauseTime = Date(timeIntervalSince1970: 1_800_000_000)
        let paused = try DevicePlaybackPosition(
            deviceID: phoneKey.deviceID, entryID: episodeID, revision: revisionID,
            positionSeconds: 7.25, isPlaying: false, epoch: 1, publishedAt: pauseTime
        )
        let savedPause = try await phone.storePlaybackProgress(paused)
        let pendingProgress = try await phone.pendingPlaybackProgress()
        XCTAssertEqual(pendingProgress, [savedPause])
        let reopenedPhone = CloudDelivery(session: phoneSession, scope: activeScope, storageDirectory: phoneStorage)
        let restoredProgress = try await reopenedPhone.pendingPlaybackProgress()
        XCTAssertEqual(restoredProgress, [savedPause], "The offline pause must survive a phone relaunch.")
        let restoredPause = try XCTUnwrap(restoredProgress.first)
        XCTAssertEqual(restoredPause.position.positionSeconds, 7.25, accuracy: 0.001)
        let phoneRelaunchVerified = restoredProgress == [savedPause]
        let offlinePauseVerified = restoredPause.position.positionSeconds == 7.25
            && bridge.journeyMetrics.phoneRequests == metricsAfterPhoneDownload.phoneRequests
        XCTAssertEqual(bridge.journeyMetrics.macRequests, macRequestsBeforePreparation,
                       "Mac makes no requests after enrolling the phone until handback.")
        XCTAssertEqual(bridge.journeyMetrics.phoneRequests, metricsAfterPhoneDownload.phoneRequests,
                       "The paused checkpoint and relaunch are local-only.")
        let macStayedOfflineDuringPhone = bridge.journeyMetrics.macRequests == macRequestsBeforePreparation

        let macCatalog = try await mac.refreshCatalog()
        XCTAssertEqual(bridge.journeyMetrics.catalogRequests, 2)
        let macRow = try XCTUnwrap(macCatalog.entries.first { $0.entryID == episodeID })
        let macCatalogMatchesPhone = phoneRow == macRow && macRow.state == .ready && macRow.revisionID == revisionID
        XCTAssertTrue(macCatalogMatchesPhone)
        let macCatalogDidNotFetchMedia = bridge.journeyMetrics.mediaRangeRequests == rangesPerClient
        XCTAssertTrue(macCatalogDidNotFetchMedia, "Mac catalog fetch must not fetch media eagerly.")

        let macProgress = JourneyTransferProgress()
        let macMedia = try await mac.download(entryID: episodeID, revisionID: revisionID) {
            macProgress.record($0)
        }
        try Self.assertVerified(macMedia, expectedBytes: expectedBytes, expectedDigest: expectedDigest)
        let macProgressValues = macProgress.values
        let macProgressPublished = !macProgressValues.isEmpty
            && macProgressValues.last?.receivedBytes == macMedia.byteCount
        XCTAssertTrue(macProgressPublished)
        let macProgressMonotonic = zip(macProgressValues, macProgressValues.dropFirst()).allSatisfy { pair in
            pair.0.receivedBytes <= pair.1.receivedBytes && pair.0.totalBytes == pair.1.totalBytes
        }
        XCTAssertTrue(macProgressMonotonic)
        let mediaCopiesMatch = phoneMedia.revisionID == macMedia.revisionID
            && phoneMedia.sha256 == macMedia.sha256 && phoneMedia.byteCount == macMedia.byteCount
        XCTAssertTrue(mediaCopiesMatch)
        let progressPublished = phoneProgressPublished && phoneProgressMonotonic
            && macProgressPublished && macProgressMonotonic
        let metricsAfterDownloads = bridge.journeyMetrics
        let mediaRangeCountsVerified = phoneMediaRangeCountMatches && macCatalogDidNotFetchMedia
            && metricsAfterDownloads.mediaRangeRequests == rangesPerClient * 2
            && metricsAfterDownloads.mediaRangeBytes == expectedBytes * 2 && mediaCopiesMatch
            && metricsAfterDownloads.macRequests == macRequestsBeforePreparation + 1 + rangesPerClient
        XCTAssertTrue(mediaRangeCountsVerified)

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
        let exactRevisionResumeVerified = resume.entryID == episodeID && resume.revision == revisionID
            && abs(resume.positionSeconds - 7.25) < 0.001 && !resume.wasPlaying
        let wrongLocalRevision = try RevisionID(rawValue: revisionID.rawValue + "-wrong")
        let mismatchTarget = HandoffResolver.resumeTarget(
            observed: observed.progress, localDeviceID: macKey.deviceID,
            localRevision: { $0 == episodeID ? wrongLocalRevision : nil }, now: pauseTime
        )
        XCTAssertEqual(mismatchTarget, .needsMedia(entryID: episodeID, revision: revisionID))

        let intent = try CloudListenerIntent(scope: activeScope, entryID: episodeID, revisionID: revisionID,
                                             kind: .completed)
        let operationID = try await reopenedPhone.queueIntent(intent)
        XCTAssertEqual(operationID, intent.operationID)
        let deliveredReceipts = try await reopenedPhone.deliverPendingIntents()
        let deliveredReceipt = try XCTUnwrap(deliveredReceipts.first { $0.operationID == operationID })
        XCTAssertEqual(deliveredReceipt.resultCode, "accepted")
        let receiptSnapshot = try await reopenedPhone.refreshReceipts()
        XCTAssertTrue(receiptSnapshot.receipts.contains(deliveredReceipt))
        XCTAssertEqual(receiptSnapshot.highWaterSequence, deliveredReceipt.serverSequence)
        let receiptDurable = deliveredReceipt.resultCode == "accepted"
            && receiptSnapshot.receipts.contains(deliveredReceipt)
            && receiptSnapshot.highWaterSequence == deliveredReceipt.serverSequence
        let completedCatalog = try await reopenedPhone.refreshCatalog()
        let completedRow = try XCTUnwrap(completedCatalog.entries.first { $0.entryID == episodeID })
        XCTAssertEqual(completedRow.state, .completed)
        XCTAssertTrue(completedRow.isTombstone)
        XCTAssertNil(completedRow.revision)
        let completionVerified = completedRow.state == .completed && completedRow.isTombstone
            && completedRow.revision == nil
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
        let replayPhone = CloudDelivery(session: phoneSession, scope: activeScope, storageDirectory: replayStorage)
        _ = try await replayPhone.refreshCatalog()
        let replayOperationID = try await replayPhone.queueIntent(intent)
        XCTAssertEqual(replayOperationID, operationID)
        let replayedReceipts = try await replayPhone.deliverPendingIntents()
        XCTAssertEqual(replayedReceipts.filter { $0.operationID == operationID }, [deliveredReceipt])
        let replaySnapshot = try await replayPhone.refreshReceipts()
        XCTAssertEqual(replaySnapshot.receipts.filter { $0.operationID == operationID }, [deliveredReceipt])
        XCTAssertEqual(replaySnapshot.highWaterSequence, deliveredReceipt.serverSequence)
        let receiptReplayVerified = replayedReceipts.filter { $0.operationID == operationID } == [deliveredReceipt]
            && replaySnapshot.receipts.filter { $0.operationID == operationID } == [deliveredReceipt]
            && replaySnapshot.highWaterSequence == deliveredReceipt.serverSequence

        let returnFault = CloudJourneyLostReturnAcknowledgement(session: macSession)
        let returningCoordinator = PreparationAuthorityCoordinator(journal: journal, transport: returnFault)
        do {
            _ = try await returningCoordinator.returnToLocal { returned in
                XCTAssertEqual(returned.scope, activeScope)
                XCTAssertTrue(returned.records.contains(where: {
                    $0.episode?.episodeID == episodeID.rawValue && $0.episode?.preparedRevisionID == revisionID.rawValue
                }))
            }
            XCTFail("The first committed return acknowledgement must be lost by the test transport.")
        } catch CloudJourneyReturnError.acknowledgementLost { }
        let didLoseAcknowledgement = await returnFault.lostAcknowledgement()
        XCTAssertTrue(didLoseAcknowledgement)
        XCTAssertEqual(try journal.load()?.phase, .applyingLocal)
        do {
            try await returningCoordinator.requireLocalAdmission()
            XCTFail("Local work stays frozen while the return acknowledgement is missing.")
        } catch PreparationAuthorityError.localWorkFrozen { }

        let reopenedEnvironment = try PreparationAuthorityStoreEnvironment.openIsolatedSyntheticDirectory(at: storageRoot)
        let reopenedJournal = try PreparationAuthorityJournalStore(libraryURL: libraryURL, feedID: activeScope.feedID,
                                                                   environment: reopenedEnvironment)
        let resumedCoordinator = PreparationAuthorityCoordinator(journal: reopenedJournal, transport: macSession)
        let returnedLocalScope = try await resumedCoordinator.resumeReturn { returned in
            XCTAssertEqual(returned.scope, activeScope)
            XCTAssertTrue(returned.records.contains(where: {
                $0.episode?.episodeID == episodeID.rawValue && $0.episode?.preparedRevisionID == revisionID.rawValue
            }))
        }
        let expectedReturnedScope = try activeScope.advancingEpoch()
        let returnedScopeMatches = returnedLocalScope == expectedReturnedScope
        XCTAssertTrue(returnedScopeMatches)
        try await resumedCoordinator.requireLocalAdmission()
        let reopenedJournalEntry = try reopenedJournal.load()
        let returnRecovered = activeScope.epoch == 1 && returnedLocalScope.epoch == 2
            && returnedScopeMatches && reopenedJournalEntry == nil
        XCTAssertTrue(returnRecovered)
        let returnedEvidence = try bridge.completeAfterReturn()
        XCTAssertEqual(returnedEvidence.returnedLocal, true)
        XCTAssertEqual(returnedEvidence.noWorkAfterReturn, true)
        XCTAssertEqual(returnedEvidence.revisionCount, 1)
        let returnedLocal = returnedEvidence.returnedLocal == true
        let noWorkAfterReturn = returnedEvidence.noWorkAfterReturn == true
        let requiredProofs = [localStartVerified, localTrafficNone, ownerEnrollmentVerified,
                              consentedSnapshotVerified, activationVerified, schedulerAfterActivationVerified,
                              explicitPhoneTransferVerified, macCatalogMatchesPhone, mediaRangeCountsVerified,
                              offlinePauseVerified,
                              phoneRelaunchVerified, macStayedOfflineDuringPhone, exactRevisionResumeVerified,
                              progressPublished, receiptDurable, completionVerified, receiptReplayVerified,
                              didLoseAcknowledgement, returnRecovered, returnedLocal, noWorkAfterReturn]
        guard requiredProofs.allSatisfy({ $0 }) else {
            return XCTFail("Journey evidence was incomplete; refusing the success marker.")
        }
        let markerPrefix = "cloud-journey.passed linuxReady=true journey=complete renderCount=1 duplicatePoll=true revisionCount=1 phoneMacRanges=verified handoff=exact-revision progress=published receipts=durable"
        let markerSuffix = [
            "completion=tombstoned",
            "receiptReplay=verified",
            "phoneRelaunch=verified",
            "localStart=verified",
            "localTraffic=none",
            "phoneEnrolled=owner-signed",
            "consentedSnapshot=verified",
            "activated=true",
            "schedulerAfterActivation=true",
            "phoneDownload=deliberate",
            "offlinePause=\(String(format: "%.2f", restoredPause.position.positionSeconds))",
            "phoneRelaunchVerified=\(phoneRelaunchVerified)",
            "macAfterPhone=\(macStayedOfflineDuringPhone)",
            "returnResponseLost=\(didLoseAcknowledgement)",
            "returnRecovered=\(returnRecovered)",
            "returnedLocal=\(returnedLocal)",
            "noWorkAfterReturn=\(noWorkAfterReturn)",
        ].joined(separator: " ")
        print("\(markerPrefix) \(markerSuffix)")
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func consentedEmptySnapshot(
        scope: PreparationAuthorityScope
    ) throws -> PreparationAuthoritySnapshot {
        let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
        let policy = try PreparationAuthorityPolicy(
            autoKeep: true, autoDownload: true, autoPrepare: true, keptLimit: 50, removeAds: true,
            timezone: "UTC", offPeakStartMinute: 13 * 60 + 30, offPeakEndMinute: 15 * 60,
            adFree: false, removeSelfPromotion: false,
            cloudLabellingApproved: true, cloudLabelProvider: "fixture"
        )
        return try PreparationAuthoritySnapshot(scope: scope, records: [.cursor(cursor), .policy(policy)])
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
