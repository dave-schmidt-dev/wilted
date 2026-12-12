import Foundation
import XCTest
import WiltedDomain
@testable import WiltedLibrary

final class CloudDeliveryTests: XCTestCase {
    func testVerifiedMultirangeDownloadAndRelaunchRetainsCatalogCacheIntentsAndProgress() async throws {
        let fixture = try CloudFixture.make(byteCount: 2_500_321, omitSourceDuration: true)
        let root = try scratch()
        let tokens = TestCloudIdentityTokens()
        let transport = CloudFixtureTransport(fixture: fixture)
        let session = makeSession(tokens: tokens, transport: transport)
        let delivery = CloudDelivery(session: session, scope: fixture.scope, storageDirectory: root)

        let snapshot = try await delivery.refreshCatalog()
        XCTAssertEqual(snapshot.scope, fixture.scope)
        XCTAssertEqual(snapshot.entries.first?.durationMilliseconds, nil)
        XCTAssertEqual(snapshot.entries.first?.revisionID, fixture.revisionID)
        XCTAssertEqual(snapshot.entries.first?.preparationProvenance?.intentID, "manual:fixture-op")
        XCTAssertEqual(snapshot.entries.first?.preparedChapters?.chapters.first?.title, "Intro")
        let requestsBeforeDownload = await transport.mediaRequestCount()
        XCTAssertEqual(requestsBeforeDownload, 0, "catalog refresh must not download audio")

        let progress = TestProgressRecorder()
        let cached = try await delivery.download(entryID: fixture.entryID, revisionID: fixture.revisionID) {
            progress.append($0.receivedBytes)
        }
        XCTAssertEqual(try Data(contentsOf: cached.fileURL), fixture.bytes)
        XCTAssertEqual(cached.sha256, fixture.sha256)
        XCTAssertEqual(cached.contentHash, "sha256:\(fixture.sha256)")
        XCTAssertEqual(progress.last, Int64(fixture.bytes.count))
        let requestCountAfterDownload = await transport.mediaRequestCount()
        XCTAssertGreaterThan(requestCountAfterDownload, 1)

        let intent = try CloudListenerIntent(scope: fixture.scope, entryID: fixture.entryID,
            revisionID: fixture.revisionID, kind: .removed)
        _ = try await delivery.queueIntent(intent)
        let position = try DevicePlaybackPosition(deviceID: "ios-fixture", entryID: fixture.entryID,
            revision: fixture.revisionID, positionSeconds: 64.5, isPlaying: false, epoch: 4,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try await delivery.storePlaybackProgress(position)

        let relaunched = CloudDelivery(session: session, scope: fixture.scope, storageDirectory: root)
        let restoredSnapshot = try await relaunched.cachedCatalog()
        XCTAssertEqual(restoredSnapshot.entries, snapshot.entries)
        let relaunchedMedia = try await relaunched.cachedMedia(entryID: fixture.entryID,
            revisionID: fixture.revisionID)
        let relaunchedIntents = try await relaunched.pendingIntents()
        let relaunchedProgress = try await relaunched.pendingPlaybackProgress()
        XCTAssertEqual(relaunchedMedia?.fileURL, cached.fileURL)
        XCTAssertEqual(relaunchedIntents, [intent])
        XCTAssertEqual(relaunchedProgress.first?.position, position)
    }

    func testWrongHashAndCancelledTransferLeaveNoInstalledOrPartialFile() async throws {
        let correctBytes = Data(repeating: 0x31, count: 2_300_000)
        let wrongFixture = try CloudFixture.make(bytes: correctBytes, expectedSHA256: String(repeating: "0", count: 64))
        let wrongRoot = try scratch()
        let wrongTransport = CloudFixtureTransport(fixture: wrongFixture)
        let wrongDelivery = CloudDelivery(session: makeSession(transport: wrongTransport),
            scope: wrongFixture.scope, storageDirectory: wrongRoot)
        _ = try await wrongDelivery.refreshCatalog()
        do {
            _ = try await wrongDelivery.download(entryID: wrongFixture.entryID, revisionID: wrongFixture.revisionID)
            XCTFail("wrong bytes must be rejected")
        } catch let error as CloudMediaError {
            XCTAssertEqual(error, .hashMismatch)
        }
        let wrongCache = try await wrongDelivery.cachedMedia(entryID: wrongFixture.entryID,
            revisionID: wrongFixture.revisionID)
        XCTAssertNil(wrongCache)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(at: wrongRoot.appendingPathComponent(
            "media-\(wrongFixture.scope.cloudCacheScopeKey)"), includingPropertiesForKeys: nil)
            .contains(where: { $0.lastPathComponent.hasSuffix(".mp3") || $0.lastPathComponent.hasPrefix(".partial-") }))

        let fixture = try CloudFixture.make(byteCount: 2_500_000)
        let root = try scratch()
        let transport = CloudFixtureTransport(fixture: fixture)
        let delivery = CloudDelivery(session: makeSession(transport: transport),
            scope: fixture.scope, storageDirectory: root)
        _ = try await delivery.refreshCatalog()
        let task = Task {
            try await delivery.download(entryID: fixture.entryID, revisionID: fixture.revisionID) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await task.value
            XCTFail("cancelled transfer must not install audio")
        } catch is CancellationError {
            // Expected after the first bounded range.
        }
        let cancelledRequestCount = await transport.mediaRequestCount()
        let cancelledCache = try await delivery.cachedMedia(entryID: fixture.entryID,
            revisionID: fixture.revisionID)
        XCTAssertEqual(cancelledRequestCount, 1)
        XCTAssertNil(cancelledCache)
        let mediaDirectory = root.appendingPathComponent("media-\(fixture.scope.cloudCacheScopeKey)")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(at: mediaDirectory,
            includingPropertiesForKeys: nil).contains(where: { $0.lastPathComponent.hasPrefix(".partial-") }))
    }

    func testSameFileDownloadIsSerializedByTheDeliveryActor() async throws {
        let fixture = try CloudFixture.make(byteCount: 64_000)
        let transport = CloudFixtureTransport(fixture: fixture)
        let delivery = CloudDelivery(session: makeSession(transport: transport),
            scope: fixture.scope, storageDirectory: try scratch())
        _ = try await delivery.refreshCatalog()
        await transport.suspendNextMediaRequest()
        let first = Task {
            try await delivery.download(entryID: fixture.entryID, revisionID: fixture.revisionID)
        }
        await transport.waitUntilMediaIsSuspended()
        do {
            _ = try await delivery.download(entryID: fixture.entryID, revisionID: fixture.revisionID)
            XCTFail("same-file downloads must be serialized")
        } catch let error as CloudDeliveryError {
            XCTAssertEqual(error, .operationInProgress)
        }
        await transport.resumeMedia()
        let firstResult = try await first.value
        XCTAssertEqual(firstResult.sha256, fixture.sha256)
    }

    func testPresentationCacheReportsWarmReuseAndRehashesChangedFile() async throws {
        let fixture = try CloudFixture.make(byteCount: 64_000)
        let delivery = CloudDelivery(session: makeSession(transport: CloudFixtureTransport(fixture: fixture)),
            scope: fixture.scope, storageDirectory: try scratch())
        _ = try await delivery.refreshCatalog()
        let downloaded = try await delivery.download(entryID: fixture.entryID, revisionID: fixture.revisionID)

        let firstLookup = try await delivery.presentationMediaLookup(
            entryID: fixture.entryID, revisionID: fixture.revisionID, reusing: nil)
        XCTAssertFalse(firstLookup.reusedVerifiedIdentity)
        let firstMedia = try XCTUnwrap(firstLookup.media)

        let warmLookup = try await delivery.presentationMediaLookup(
            entryID: fixture.entryID, revisionID: fixture.revisionID, reusing: firstMedia)
        XCTAssertTrue(warmLookup.reusedVerifiedIdentity)
        XCTAssertEqual(warmLookup.media, firstMedia)

        let damaged = Data(repeating: 0x7f, count: fixture.bytes.count)
        let file = try FileHandle(forWritingTo: downloaded.fileURL)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: damaged)
        try file.synchronize()
        try file.close()
        let changedLookup = try await delivery.presentationMediaLookup(
            entryID: fixture.entryID, revisionID: fixture.revisionID, reusing: firstMedia)
        XCTAssertFalse(changedLookup.reusedVerifiedIdentity)
        XCTAssertNil(changedLookup.media)
        let strictlyVerified = try await delivery.cachedMedia(entryID: fixture.entryID,
            revisionID: fixture.revisionID)
        XCTAssertNil(strictlyVerified, "normal cachedMedia always re-hashes current bytes")
    }

    func testExpiredMediaAuthorizationRefreshesOnceButRevocationAndIntentDoNotRetry() async throws {
        let fixture = try CloudFixture.make(byteCount: 2_400_000)
        let firstRange = "bytes=0-\(CloudMediaTransfer.chunkSize - 1)"
        let secondRange = "bytes=\(CloudMediaTransfer.chunkSize)-\(CloudMediaTransfer.chunkSize * 2 - 1)"
        let thirdRange = "bytes=\(CloudMediaTransfer.chunkSize * 2)-\(fixture.bytes.count - 1)"
        let scenarios: [(CloudFixtureTransport.MediaAuth, [String])] = [
            (.expireFirst, [firstRange, firstRange, secondRange, thirdRange]),
            (.expireAfterFirstRange, [firstRange, secondRange, secondRange, thirdRange])
        ]
        for (auth, expectedRanges) in scenarios {
            let expiredTokens = TestCloudIdentityTokens()
            let expiredTransport = CloudFixtureTransport(fixture: fixture, mediaAuth: auth)
            let expiredDelivery = CloudDelivery(
                session: makeSession(tokens: expiredTokens, transport: expiredTransport),
                scope: fixture.scope, storageDirectory: try scratch())
            _ = try await expiredDelivery.refreshCatalog()
            _ = try await expiredDelivery.download(entryID: fixture.entryID, revisionID: fixture.revisionID)
            XCTAssertEqual(expiredTokens.refreshCount, 1)
            let unauthorizedCount = await expiredTransport.mediaUnauthorizedCount()
            let mediaRanges = await expiredTransport.mediaRangeOrder()
            XCTAssertEqual(unauthorizedCount, 1)
            XCTAssertEqual(mediaRanges, expectedRanges,
                           "a mid-transfer 401 must retry only the failed range")
        }

        let revokedTokens = TestCloudIdentityTokens()
        let revokedTransport = CloudFixtureTransport(fixture: fixture, mediaAuth: .revoked)
        let revokedDelivery = CloudDelivery(session: makeSession(tokens: revokedTokens, transport: revokedTransport),
            scope: fixture.scope, storageDirectory: try scratch())
        _ = try await revokedDelivery.refreshCatalog()
        do {
            _ = try await revokedDelivery.download(entryID: fixture.entryID, revisionID: fixture.revisionID)
            XCTFail("revoked device must be denied")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedStatus(403))
        }
        XCTAssertEqual(revokedTokens.refreshCount, 0)

        let intentTokens = TestCloudIdentityTokens()
        let intentTransport = CloudFixtureTransport(fixture: fixture, intentStatus: 401)
        let intentDelivery = CloudDelivery(session: makeSession(tokens: intentTokens, transport: intentTransport),
            scope: fixture.scope, storageDirectory: try scratch())
        _ = try await intentDelivery.refreshCatalog()
        let intent = try CloudListenerIntent(scope: fixture.scope, entryID: fixture.entryID,
            revisionID: fixture.revisionID, kind: .completed)
        _ = try await intentDelivery.queueIntent(intent)
        do {
            _ = try await intentDelivery.deliverPendingIntents()
            XCTFail("expired intent request must remain queued")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedStatus(401))
        }
        XCTAssertEqual(intentTokens.refreshCount, 0)
        let pendingAfterDeniedIntent = try await intentDelivery.pendingIntents()
        XCTAssertEqual(pendingAfterDeniedIntent, [intent])

        let localTokens = TestCloudIdentityTokens()
        let localTransport = CloudFixtureTransport(fixture: fixture)
        let localSession = CloudSession(mode: .local, keyStore: TestCloudDeviceKeyStore(),
            identityTokenStore: localTokens, transport: localTransport)
        do {
            _ = try await localSession.fetchCatalogPage(scope: fixture.scope, afterSequence: 0)
            XCTFail("Local mode must stay inert")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .disabledInLocalMode)
        }
        XCTAssertEqual(localTokens.loadCount, 0)
        XCTAssertEqual(localTokens.refreshCount, 0)
        let localRequests = await localTransport.requestCount()
        XCTAssertEqual(localRequests, 0)
    }

    func testOutboxOrderHandbackAndLateReceiptsSurviveEpochChange() async throws {
        let fixture = try CloudFixture.make(byteCount: 128_000, epoch: 4)
        let root = try scratch()
        let transport = CloudFixtureTransport(fixture: fixture)
        let session = makeSession(transport: transport)
        let delivery = CloudDelivery(session: session, scope: fixture.scope, storageDirectory: root)
        _ = try await delivery.refreshCatalog()
        let remove = try CloudListenerIntent(scope: fixture.scope, entryID: fixture.entryID,
            revisionID: fixture.revisionID, kind: .removed)
        let restore = try CloudListenerIntent(scope: fixture.scope, entryID: fixture.entryID,
            revisionID: fixture.revisionID, kind: .restore)
        _ = try await delivery.queueIntent(remove)
        _ = try await delivery.queueIntent(restore)
        let position = try DevicePlaybackPosition(deviceID: "ios-fixture", entryID: fixture.entryID,
            revision: fixture.revisionID, positionSeconds: 73, isPlaying: false, epoch: 8,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_001))
        let checkpoint = try await delivery.storePlaybackProgress(position)
        let exported = try await delivery.exportHandback()
        XCTAssertEqual(exported.pendingIntents.map(\.operationID), [remove.operationID, restore.operationID])

        let successorScope = try PreparationAuthorityScope(ownerID: fixture.scope.ownerID,
            projectID: fixture.scope.projectID, producerID: fixture.scope.producerID,
            feedID: fixture.scope.feedID, epoch: fixture.scope.epoch + 1)
        let successor = CloudDelivery(session: session, scope: successorScope, storageDirectory: root)
        try await successor.adoptHandback(exported)
        let forwarded = try await successor.pendingIntents()
        XCTAssertEqual(forwarded.map(\.operationID), [remove.operationID, restore.operationID])
        XCTAssertEqual(forwarded.map(\.expectedEpoch), [fixture.scope.epoch, fixture.scope.epoch])
        XCTAssertTrue(forwarded.allSatisfy { $0.scope == successorScope })
        let forwardedProgress = try await successor.pendingPlaybackProgress()
        XCTAssertEqual(forwardedProgress.first?.position, position)
        XCTAssertEqual(forwardedProgress.first?.scope, successorScope)

        let sent = try await successor.deliverPendingIntents()
        XCTAssertEqual(sent.map(\.kind), [.removed, .restore])
        let sentOrder = await transport.intentOrder()
        XCTAssertEqual(sentOrder, ["removed", "restore"])
        let receiptSnapshot = try await successor.refreshReceipts()
        XCTAssertEqual(receiptSnapshot.highWaterSequence, 2)
        XCTAssertEqual(receiptSnapshot.receipts.map(\.operationID), [remove.operationID, restore.operationID])
        XCTAssertEqual(receiptSnapshot.receipts.first?.acceptedEpoch, successorScope.epoch)
        let successorPending = try await successor.pendingIntents()
        XCTAssertEqual(successorPending, [])

        let repeatedHandback = try CloudHandbackSnapshot(scope: successorScope,
            catalog: CloudCatalogSnapshot(scope: successorScope, entries: exported.catalog.entries,
                cursor: exported.catalog.cursor, resetRequired: exported.catalog.resetRequired),
            receiptHighWater: receiptSnapshot.highWaterSequence,
            receipts: receiptSnapshot.receipts,
            pendingIntents: [try remove.forwarded(to: successorScope),
                             try restore.forwarded(to: successorScope)],
            playbackProgress: forwardedProgress)
        let repeatedAdoption = CloudDelivery(session: session, scope: successorScope, storageDirectory: root)
        try await repeatedAdoption.adoptHandback(repeatedHandback)
        let repeatedPending = try await repeatedAdoption.pendingIntents()
        XCTAssertEqual(repeatedPending, [])
        _ = try await repeatedAdoption.deliverPendingIntents()
        let orderAfterRepeatedAdoption = await transport.intentOrder()
        XCTAssertEqual(orderAfterRepeatedAdoption, ["removed", "restore"])

        let relaunched = CloudDelivery(session: session, scope: successorScope, storageDirectory: root)
        let relaunchedReceipts = try await relaunched.cachedReceipts()
        let relaunchedForwardedProgress = try await relaunched.pendingPlaybackProgress()
        XCTAssertEqual(relaunchedReceipts, receiptSnapshot)
        XCTAssertEqual(relaunchedForwardedProgress, forwardedProgress)
        XCTAssertEqual(checkpoint.position.revision, fixture.revisionID)
    }

    func testSuspendedCatalogAndReceiptRefreshDoNotOverwriteNewOutboxOrProgress() async throws {
        let fixture = try CloudFixture.make(byteCount: 512_000)
        let root = try scratch()
        let transport = CloudFixtureTransport(fixture: fixture)
        let session = makeSession(transport: transport)
        let delivery = CloudDelivery(session: session, scope: fixture.scope, storageDirectory: root)
        _ = try await delivery.refreshCatalog()

        let firstIntent = try CloudListenerIntent(scope: fixture.scope, entryID: fixture.entryID,
            revisionID: fixture.revisionID, kind: .removed)
        let firstPosition = try DevicePlaybackPosition(deviceID: "ios-fixture", entryID: fixture.entryID,
            revision: fixture.revisionID, positionSeconds: 20, isPlaying: false, epoch: 2,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_002))
        await transport.suspendNextCatalogRequest()
        let catalogTask = Task { try await delivery.refreshCatalog() }
        await transport.waitUntilCatalogIsSuspended()
        _ = try await delivery.queueIntent(firstIntent)
        _ = try await delivery.storePlaybackProgress(firstPosition)
        await transport.resumeCatalog()
        _ = try await catalogTask.value
        let afterCatalogRace = CloudDelivery(session: session, scope: fixture.scope, storageDirectory: root)
        let catalogRaceIntents = try await afterCatalogRace.pendingIntents()
        let catalogRaceProgress = try await afterCatalogRace.pendingPlaybackProgress()
        XCTAssertEqual(catalogRaceIntents, [firstIntent])
        XCTAssertEqual(catalogRaceProgress.first?.position, firstPosition)

        _ = try await afterCatalogRace.deliverPendingIntents()
        let secondIntent = try CloudListenerIntent(scope: fixture.scope, entryID: fixture.entryID,
            revisionID: fixture.revisionID, kind: .restore)
        let secondPosition = try DevicePlaybackPosition(deviceID: "ios-fixture", entryID: fixture.entryID,
            revision: fixture.revisionID, positionSeconds: 15, isPlaying: false, epoch: 2,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_003))
        await transport.suspendNextReceiptRequest()
        let receiptsTask = Task { try await afterCatalogRace.refreshReceipts() }
        await transport.waitUntilReceiptsAreSuspended()
        _ = try await afterCatalogRace.queueIntent(secondIntent)
        _ = try await afterCatalogRace.storePlaybackProgress(secondPosition)
        await transport.resumeReceipts()
        _ = try await receiptsTask.value

        let afterReceiptRace = CloudDelivery(session: session, scope: fixture.scope, storageDirectory: root)
        let receiptRaceIntents = try await afterReceiptRace.pendingIntents()
        let receiptRaceProgress = try await afterReceiptRace.pendingPlaybackProgress()
        let receiptRaceReceipts = try await afterReceiptRace.cachedReceipts()
        XCTAssertEqual(receiptRaceIntents, [secondIntent])
        XCTAssertEqual(receiptRaceProgress.first?.position, secondPosition)
        XCTAssertEqual(receiptRaceReceipts.receipts.map(\.operationID), [firstIntent.operationID])
    }

    func testCatalogResetIsAtomicAndRowsOrderByServerSequence() async throws {
        let fixture = try CloudFixture.make(byteCount: 32_000)
        let root = try scratch()
        let transport = CloudFixtureTransport(fixture: fixture)
        let delivery = CloudDelivery(session: makeSession(transport: transport),
            scope: fixture.scope, storageDirectory: root)
        let original = try await delivery.refreshCatalog()
        let initialRows = try JSONDecoder().decode(CloudCatalogPage.self, from: fixture.page).episodes
        let rowBytes = try JSONEncoder().encode(initialRows)
        let rowObjects = try JSONSerialization.jsonObject(with: rowBytes) as! [[String: Any]]
        await transport.enqueueCatalogResponse(CloudHTTPResponse(status: 200, body: try fixture.resetPage(
            snapshotSequence: 2, complete: false, nextEpisodeID: "item-z", rows: rowObjects)))
        await transport.enqueueCatalogResponse(CloudHTTPResponse(status: 503, body: Data()))
        do {
            _ = try await delivery.refreshCatalog()
            XCTFail("incomplete reset must remain uncommitted after a failed page")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedStatus(503))
        }
        let retained = try await delivery.cachedCatalog()
        XCTAssertEqual(retained.entries, original.entries)
        XCTAssertEqual(retained.cursor, original.cursor)

        let otherRow: [String: Any] = ["episodeID": "item-cloud-later", "serverSequence": 3,
            "title": "Later sequence", "state": "present", "tombstone": false]
        let earlierRow: [String: Any] = ["episodeID": "item-cloud-earlier", "serverSequence": 1,
            "title": "Earlier sequence", "state": "present", "tombstone": false]
        let orderedPage = try fixture.resetPage(snapshotSequence: 4, rows: [otherRow, earlierRow])
        let decoded = try JSONDecoder().decode(CloudCatalogPage.self, from: orderedPage)
        let orderedSnapshot = CloudCatalogSnapshot(scope: fixture.scope, entries: decoded.episodes,
            cursor: CloudCatalogCursor(afterSequence: 4), resetRequired: true)
        XCTAssertEqual(orderedSnapshot.orderedEntries.map(\.entryID.rawValue),
            ["item-cloud-earlier", "item-cloud-later"])
    }

    func testDeltaRejectsNegativeNextCursor() throws {
        let object: [String: Any] = [
            "protocolVersion": 1,
            "resetRequired": false,
            "nextCursor": -1,
            "complete": true,
            "episodes": [[String: Any]](),
            "changes": [[String: Any]](),
        ]
        let body = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try JSONDecoder().decode(CloudCatalogPage.self, from: body))
    }

    func testOnlyReadyCatalogRowsRequireNonemptyTitle() throws {
        let fixture = try CloudFixture.make(byteCount: 16_000)
        let original = try JSONSerialization.jsonObject(with: fixture.page) as! [String: Any]
        var rows = original["episodes"] as! [[String: Any]]
        rows[0]["title"] = ""
        rows[0]["state"] = "present"
        rows[0].removeValue(forKey: "revision")
        var nonReady = original
        nonReady["episodes"] = rows
        XCTAssertNoThrow(try JSONDecoder().decode(CloudCatalogPage.self,
            from: JSONSerialization.data(withJSONObject: nonReady)))

        rows[0].removeValue(forKey: "title")
        nonReady["episodes"] = rows
        XCTAssertNoThrow(try JSONDecoder().decode(CloudCatalogPage.self,
            from: JSONSerialization.data(withJSONObject: nonReady)))

        var ready = original
        var readyRows = ready["episodes"] as! [[String: Any]]
        readyRows[0]["title"] = ""
        ready["episodes"] = readyRows
        XCTAssertThrowsError(try JSONDecoder().decode(CloudCatalogPage.self,
            from: JSONSerialization.data(withJSONObject: ready)))
    }

    func testCatalogVisibilityFoldUsesExactRevisionAndOperationOrder() throws {
        let fixture = try CloudFixture.make(byteCount: 16_000)
        let page = try JSONDecoder().decode(CloudCatalogPage.self, from: fixture.page)
        let snapshot = CloudCatalogSnapshot(scope: fixture.scope, entries: page.episodes,
            cursor: CloudCatalogCursor(afterSequence: 1), resetRequired: false)
        let removed = try listenerIntent(fixture, kind: .removed)
        let restore = try listenerIntent(fixture, kind: .restore)
        let completed = try listenerIntent(fixture, kind: .completed)
        let removedReceipt = try listenerReceipt(removed, resultCode: "accepted", sequence: 1)
        let restoredReceipt = try listenerReceipt(restore, resultCode: "accepted", sequence: 2)
        let restoreBeforeRemove = try listenerReceipt(restore, resultCode: "accepted", sequence: 8)
        let removeAfterRestore = try listenerReceipt(removed, resultCode: "accepted", sequence: 9)
        let queuedRestore = try listenerReceipt(restore, resultCode: "queued", sequence: 3)
        let completedReceipt = try listenerReceipt(completed, resultCode: "accepted", sequence: 4)
        let alreadyCompletedRestore = try listenerReceipt(restore, resultCode: "already_completed", sequence: 5)
        let deniedRemoval = try listenerReceipt(removed, resultCode: "revision_unavailable", sequence: 6)
        let unknownOutcome = try listenerReceipt(removed, resultCode: "future_result", sequence: 7)
        let wrongRevision = try RevisionID.derive(podcastDownloadedAudioItemID: fixture.entryID,
            contentHash: "sha256:\(String(repeating: "0", count: 64))")
        let wrongRevisionReceipt = try listenerReceipt(removed, revisionID: wrongRevision,
            resultCode: "accepted", sequence: 8)
        let unknownEntryIntent = try CloudListenerIntent(scope: fixture.scope,
            entryID: ItemID(rawValue: "item-cloud-unknown"), revisionID: fixture.revisionID, kind: .removed)

        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [removedReceipt, restoredReceipt], pending: []), [])
        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [restoredReceipt, removedReceipt], pending: []), [])
        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [removeAfterRestore, restoreBeforeRemove], pending: []),
                       [fixture.entryID])
        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [removedReceipt], pending: [restore]), [])
        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [], pending: [restore, removed]), [fixture.entryID])
        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [removedReceipt, queuedRestore], pending: []), [])
        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [completedReceipt, restoredReceipt], pending: [restore]),
                       [fixture.entryID])
        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [alreadyCompletedRestore], pending: [restore]),
                       [fixture.entryID])
        XCTAssertEqual(snapshot.hiddenEntryIDs(receipts: [deniedRemoval, unknownOutcome, wrongRevisionReceipt],
                                               pending: [unknownEntryIntent]), [])

        let tombstone = try JSONDecoder().decode(CloudCatalogItem.self,
            from: JSONSerialization.data(withJSONObject: [
                "episodeID": fixture.entryID.rawValue, "serverSequence": 10,
                "state": "removed", "tombstone": true
            ]))
        let tombstoneSnapshot = CloudCatalogSnapshot(scope: fixture.scope, entries: [tombstone],
            cursor: CloudCatalogCursor(afterSequence: 10), resetRequired: true)
        XCTAssertEqual(tombstoneSnapshot.hiddenEntryIDs(receipts: [restoredReceipt], pending: [restore]),
                       [fixture.entryID])
    }

    func testReceiptIdentityConflictPreservesQueuedIntentAndRejectsDamagedDuplicateCatalog() async throws {
        let fixture = try CloudFixture.make(byteCount: 48_000)
        let root = try scratch()
        let transport = CloudFixtureTransport(fixture: fixture)
        let delivery = CloudDelivery(session: makeSession(transport: transport),
            scope: fixture.scope, storageDirectory: root)
        _ = try await delivery.refreshCatalog()
        let intent = try CloudListenerIntent(scope: fixture.scope, entryID: fixture.entryID,
            revisionID: fixture.revisionID, kind: .removed)
        _ = try await delivery.queueIntent(intent)
        let conflictingReceipt: [String: Any] = [
            "operationID": intent.operationID.rawValue,
            "episodeID": "item-cloud-other",
            "revisionID": fixture.revisionID.rawValue,
            "kind": intent.kind.rawValue,
            "expectedEpoch": intent.expectedEpoch,
            "acceptedEpoch": fixture.scope.epoch,
            "resultCode": "accepted",
            "serverSequence": 1
        ]
        await transport.enqueueReceiptResponse(try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1, "highWater": 1, "nextCursor": 1,
            "complete": true, "receipts": [conflictingReceipt]
        ]))
        do {
            _ = try await delivery.refreshReceipts()
            XCTFail("a conflicting operation receipt must not retire an outbox row")
        } catch let error as CloudDeliveryError {
            XCTAssertEqual(error, .operationIDConflict)
        }
        let retainedIntent = try await delivery.pendingIntents()
        let retainedReceipts = try await delivery.cachedReceipts()
        XCTAssertEqual(retainedIntent, [intent])
        XCTAssertEqual(retainedReceipts.highWaterSequence, 0)
        XCTAssertEqual(retainedReceipts.receipts, [])

        let catalog = try JSONDecoder().decode(CloudCatalogPage.self, from: fixture.page)
        guard let item = catalog.episodes.first else { return XCTFail("fixture catalog row missing") }
        let store = CloudCatalogStore(storageDirectory: root, scope: fixture.scope)
        var damaged = try store.load()
        damaged.catalogEntries = [item, item]
        try store.save(damaged)
        XCTAssertThrowsError(try CloudCatalogStore(storageDirectory: root, scope: fixture.scope).load())
    }

    func testFailedCacheReplacementAndReadErrorDoNotDeleteUnexpectedPath() async throws {
        let fixture = try CloudFixture.make(byteCount: 48_000)
        let root = try scratch()
        let store = CloudCatalogStore(storageDirectory: root, scope: fixture.scope)
        let target = try store.mediaURL(entryID: fixture.entryID, revisionID: fixture.revisionID)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let cache = CloudMediaCache(store: store)
        XCTAssertThrowsError(try cache.cached(scope: fixture.scope, entryID: fixture.entryID,
            descriptor: fixture.descriptor))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))

        let temporary = try store.mediaDirectory().appendingPathComponent("test-partial")
        try Data(repeating: 0x33, count: fixture.bytes.count).write(to: temporary)
        XCTAssertThrowsError(try cache.install(temporary: temporary, scope: fixture.scope,
            entryID: fixture.entryID, descriptor: fixture.descriptor))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporary.path))
    }

    private func makeSession(tokens: TestCloudIdentityTokens = TestCloudIdentityTokens(),
                             transport: CloudFixtureTransport) -> CloudSession {
        CloudSession(mode: .synthetic, keyStore: TestCloudDeviceKeyStore(),
                     identityTokenStore: tokens, transport: transport)
    }

    private func listenerIntent(_ fixture: CloudFixture,
                                kind: CloudListenerIntent.Kind) throws -> CloudListenerIntent {
        try CloudListenerIntent(scope: fixture.scope, entryID: fixture.entryID,
                                 revisionID: fixture.revisionID, kind: kind)
    }

    private func listenerReceipt(_ intent: CloudListenerIntent, revisionID: RevisionID? = nil,
                                 resultCode: String, sequence: Int64) throws -> CloudIntentReceipt {
        let payload: [String: Any] = [
            "operationID": intent.operationID.rawValue,
            "episodeID": intent.entryID.rawValue,
            "revisionID": (revisionID ?? intent.revisionID).rawValue,
            "kind": intent.kind.rawValue,
            "expectedEpoch": intent.expectedEpoch,
            "acceptedEpoch": intent.scope.epoch,
            "resultCode": resultCode,
            "serverSequence": sequence
        ]
        return try JSONDecoder().decode(CloudIntentReceipt.self,
            from: JSONSerialization.data(withJSONObject: payload))
    }

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wilted-cloud-delivery-tests-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
