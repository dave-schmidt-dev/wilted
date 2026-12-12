import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacCloudPreparationTests: XCTestCase {
    func testVerifiedRevisionReturnsToLocalAndRelaunchUsesCacheWithoutServiceCalls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wilted-authority-test-mac-cloud-handback-\(UUID().uuidString.lowercased())"
        )
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        let feedURL = URL(string: "https://feeds.example.org/cloud-handback.xml")!
        let entry = try makeWiltedMacCloudEntry(feedURL: feedURL, guid: "verified-return", title: "Verified return")
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let episode = try Self.episode(entry: entry, feedURL: feedURL, feedID: feedID)
        let cloudScope = try PreparationAuthorityScope(
            ownerID: "owner-test", projectID: "wilted-test", producerID: "mac-test",
            feedID: feedID.rawValue, epoch: 1
        )
        let localScope = try cloudScope.advancingEpoch()
        let authority = try Self.authority(scope: cloudScope, episode: episode, revisionID: entry.revisionID)
        let cloudTransport = WiltedMacCloudFixtureTransport(entries: [entry], failIntents: false)
        let observedTransport = MacCloudRequestCounter(base: cloudTransport)
        let session = CloudSession(
            mode: .synthetic, keyStore: WiltedMacCloudFixtureKeyStore(),
            identityTokenStore: WiltedMacCloudFixtureTokenStore(), transport: observedTransport
        )
        let cacheDirectory = root.appendingPathComponent("cloud-cache", isDirectory: true)
        let activeDelivery = CloudDelivery(session: session, scope: cloudScope, storageDirectory: cacheDirectory)
        _ = try await activeDelivery.refreshCatalog()
        let cached = try await activeDelivery.download(entryID: entry.entryID, revisionID: entry.revisionID)
        XCTAssertEqual(cached.scope, cloudScope)

        let model = try await Self.makeModel(
            root: root, environment: environment, feedURL: feedURL,
            feedID: feedID, episode: episode, scope: cloudScope, authority: authority,
            session: session, cacheDirectory: cacheDirectory, delivery: activeDelivery
        )
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        let transfer = MacAuthorityReturnTransport(snapshot: authority)
        let returnedScope = try await model.returnCloudPreparationAuthorityToLocal(
            feedID: feedID, transport: transfer
        )
        XCTAssertEqual(returnedScope, localScope)

        let store = try XCTUnwrap(model.store)
        let importedValue = try await store.readyRevision(for: entry.entryID, revisionID: entry.revisionID)
        let imported = try XCTUnwrap(importedValue)
        XCTAssertNotEqual(imported.mediaURL, cached.fileURL)
        XCTAssertEqual(try MediaHash.sha256(fileAt: imported.mediaURL), cached.contentHash)
        let localReprocessing = try await store.podcastEpisodesToPrepareAgain()
        XCTAssertTrue(localReprocessing.isEmpty,
                      "a verified cloud revision must not enter Local automatic reprocessing")
        XCTAssertNil(model.cloudAuthorityScope, "Local return must stop the active cloud projection")

        await model.close()
        await observedTransport.resetCount()
        let reopenedEnvironment = try PreparationAuthorityStoreEnvironment.openIsolatedSyntheticDirectory(at: root)
        let restarted = WiltedMacModel(
            arguments: [], stateDirectoryOverride: root,
            storeBootstrap: { url in
                try LocalLibraryStore(url: url, preparationAuthorityEnvironment: reopenedEnvironment)
            },
            cloudDeliveryFactory: { scope in
                CloudDelivery(session: session, scope: scope, storageDirectory: cacheDirectory)
            },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await restarted.close() }
        restarted.startStoreBootstrap()
        await restarted.waitForStoreBootstrap()
        XCTAssertEqual(restarted.startupState, .ready)
        await WiltedMacHeadless.drainDecisions(restarted)
        let startupServiceCalls = await observedTransport.requestCount()
        XCTAssertEqual(startupServiceCalls, 0,
                       "confirmed Local startup may use retained cache, never contact cloud services")
        XCTAssertEqual(restarted.cloudHandbackSnapshot?.scope, localScope)
        let restartedStore = try XCTUnwrap(restarted.store)
        let restoredValue = try await restartedStore.readyRevision(
            for: entry.entryID, revisionID: entry.revisionID)
        let restored = try XCTUnwrap(restoredValue)
        XCTAssertEqual(try MediaHash.sha256(fileAt: restored.mediaURL), cached.contentHash)
        let row = try XCTUnwrap(restarted.episodes.first { $0.id == entry.entryID.rawValue })
        let verdict = await restarted.automaticPreparationVerdict(for: row)
        XCTAssertEqual(verdict, .suppressed, "verified audio stays out of automatic preparation")
        XCTAssertNil(restarted.cloudHandbackInstruction, "a verified import needs no manual recovery")
    }

    func testUncachedCloudRevisionWaitsAcrossLocalRelaunchForExplicitDownloadAndPrepare() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wilted-authority-test-mac-cloud-uncached-handback-\(UUID().uuidString.lowercased())"
        )
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        let feedURL = URL(string: "https://feeds.example.org/cloud-handback-uncached.xml")!
        let entry = try makeWiltedMacCloudEntry(feedURL: feedURL, guid: "uncached-return", title: "Uncached return")
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let episode = try Self.episode(entry: entry, feedURL: feedURL, feedID: feedID)
        let cloudScope = try PreparationAuthorityScope(
            ownerID: "owner-test", projectID: "wilted-test", producerID: "mac-test",
            feedID: feedID.rawValue, epoch: 1
        )
        let localScope = try cloudScope.advancingEpoch()
        let authority = try Self.authority(scope: cloudScope, episode: episode, revisionID: entry.revisionID)
        let cloudTransport = WiltedMacCloudFixtureTransport(entries: [entry], failIntents: false)
        let observedTransport = MacCloudRequestCounter(base: cloudTransport)
        let session = CloudSession(
            mode: .synthetic, keyStore: WiltedMacCloudFixtureKeyStore(),
            identityTokenStore: WiltedMacCloudFixtureTokenStore(), transport: observedTransport
        )
        let cacheDirectory = root.appendingPathComponent("cloud-cache", isDirectory: true)
        let activeDelivery = CloudDelivery(session: session, scope: cloudScope, storageDirectory: cacheDirectory)
        _ = try await activeDelivery.refreshCatalog()
        let activeCachedMedia = try await activeDelivery.cachedMedia(
            entryID: entry.entryID, revisionID: entry.revisionID
        )
        XCTAssertNil(activeCachedMedia, "catalog refresh does not download the cloud media")

        let model = try await Self.makeModel(
            root: root, environment: environment, feedURL: feedURL,
            feedID: feedID, episode: episode, scope: cloudScope, authority: authority,
            session: session, cacheDirectory: cacheDirectory, delivery: activeDelivery
        )
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        model.podcastOperationMessage = "Earlier Local action remains visible."
        let earlierUndo = WiltedMacDismissedEpisode(
            id: "earlier-local-removal", feedID: feedID.rawValue, title: "Earlier episode",
            feedTitle: "Synthetic handback", dismissedAt: Date(), hasPreparationHistory: false
        )
        model.undoableRemoval = earlierUndo
        model.undoableSkip = model.episodes.first { $0.id == entry.entryID.rawValue }
        let transfer = MacAuthorityReturnTransport(snapshot: authority)
        let returnedScope = try await model.returnCloudPreparationAuthorityToLocal(
            feedID: feedID, transport: transfer
        )
        XCTAssertEqual(returnedScope, localScope)
        XCTAssertNil(model.cloudAuthorityScope, "Local return stops the cloud projection")
        XCTAssertEqual(model.podcastOperationMessage, "Earlier Local action remains visible.")
        XCTAssertEqual(model.undoableRemoval, earlierUndo)
        XCTAssertEqual(model.undoableSkip?.id, entry.entryID.rawValue)
        XCTAssertEqual(
            model.cloudOperationMessage,
            "Cloud audio for Uncached return isn't on this Mac. Choose Download, then Prepare in its Local row."
        )
        let originalStore = try XCTUnwrap(model.store)
        let originalHold = try await originalStore.hasUnresolvedCloudPreparationImport(for: entry.entryID)
        XCTAssertTrue(originalHold)
        let originalReady = try await originalStore.readyRevision(for: entry.entryID)
        XCTAssertNil(originalReady)

        await model.close()
        await observedTransport.resetCount()
        let reopenedEnvironment = try PreparationAuthorityStoreEnvironment.openIsolatedSyntheticDirectory(at: root)
        let localAudio = Data(repeating: 0x5a, count: entry.audio.count)
        let localDownloadCounter = DownloadAttemptCounter()
        let localEnclosureURL = URL(string: "https://media.example.test/cloud-fixture/\(entry.guid).mp3")!
        let localTransport = CountingPodcastDownloadTransport(counter: localDownloadCounter, events: [
            .response(.init(
                url: localEnclosureURL, statusCode: 200, mediaType: "audio/mpeg",
                expectedByteCount: Int64(localAudio.count)
            )),
            .data(localAudio),
        ])
        let localPreparationCounter = DownloadAttemptCounter()
        let restarted = WiltedMacModel(
            arguments: [], stateDirectoryOverride: root,
            storeBootstrap: { url in
                try LocalLibraryStore(url: url, preparationAuthorityEnvironment: reopenedEnvironment)
            },
            podcastDownloadTransportFactory: { localTransport },
            podcastMediaValidatorFactory: { StubPodcastMediaValidator(duration: 120) },
            podcastPipelineRunnerFactory: { CloudHandbackCountingRunner(counter: localPreparationCounter) },
            pipelineFingerprint: "cloud-handback-explicit-local-preparation",
            cloudDeliveryFactory: { scope in
                CloudDelivery(session: session, scope: scope, storageDirectory: cacheDirectory)
            },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await restarted.close() }
        restarted.startStoreBootstrap()
        await restarted.waitForStoreBootstrap()
        await WiltedMacHeadless.drainDecisions(restarted)
        let localServiceCalls = await observedTransport.requestCount()
        XCTAssertEqual(localServiceCalls, 0, "confirmed Local restart never contacts cloud services")
        XCTAssertEqual(restarted.cloudHandbackSnapshot?.scope, localScope)
        XCTAssertEqual(
            restarted.cloudOperationMessage,
            "Cloud audio for Uncached return isn't on this Mac. Choose Download, then Prepare in its Local row."
        )

        let restartedStore = try XCTUnwrap(restarted.store)
        let heldAfterRestart = try await restartedStore.hasUnresolvedCloudPreparationImport(for: entry.entryID)
        XCTAssertTrue(heldAfterRestart)
        let row = try XCTUnwrap(restarted.episodes.first { $0.id == entry.entryID.rawValue })
        XCTAssertEqual(row.downloadState, .notDownloaded)
        restarted.downloadEpisode(row)
        await restarted.waitForPodcastOperations()
        await restarted.waitForPodcastPreparationOperationsForTesting()

        XCTAssertEqual(localDownloadCounter.count, 1, "the explicit Local Download row claims one transfer")
        XCTAssertEqual(localPreparationCounter.count, 0, "download arrival does not automatically reprocess cloud work")
        let downloaded = try XCTUnwrap(restarted.episodes.first { $0.id == entry.entryID.rawValue })
        XCTAssertEqual(downloaded.downloadState, .completed)
        XCTAssertFalse(downloaded.preparationState.isPrepared)
        XCTAssertEqual(
            restarted.podcastOperationMessage,
            "Local audio is ready for Uncached return. Choose Prepare in its row to continue."
        )
        XCTAssertEqual(
            restarted.cloudOperationMessage,
            "Local audio is ready for Uncached return. Choose Prepare in its row to continue."
        )
        let heldAfterDownload = try await restartedStore.hasUnresolvedCloudPreparationImport(for: entry.entryID)
        XCTAssertTrue(heldAfterDownload, "manual download does not delete or expire the handback hold")

        let explicitPreparationStarted = restarted.prepareEpisode(
            downloaded, policySnapshot: restarted.preparationPolicySnapshot(for: downloaded)
        )
        XCTAssertTrue(explicitPreparationStarted, "the Local Prepare action bypasses only automatic hold")
        XCTAssertNil(restarted.cloudHandbackInstruction, "an active preparation must not ask for a second click")
        await restarted.waitForPodcastPreparationOperationsForTesting()
        XCTAssertEqual(localPreparationCounter.count, 1, "an explicit Local Prepare reaches the existing pipeline")
        restarted.updateEpisode(downloaded.id) { $0.preparationState = .prepared(summary: "Ready") }
        XCTAssertNil(restarted.cloudHandbackInstruction, "a prepared Local row needs no further action")
        restarted.episodes = []
        XCTAssertNil(restarted.cloudHandbackInstruction, "the hint must disappear with its row")
    }

    func testSecondCloudFeedIsRefusedBeforeAuthorityTransfer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wilted-authority-test-mac-cloud-feed-guard-\(UUID().uuidString.lowercased())"
        )
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        let firstURL = URL(string: "https://feeds.example.org/cloud-first.xml")!
        let secondURL = URL(string: "https://feeds.example.org/cloud-second.xml")!
        let firstID = try ItemID.derivePodcastFeed(from: firstURL)
        let secondID = try ItemID.derivePodcastFeed(from: secondURL)
        let firstScope = try PreparationAuthorityScope(
            ownerID: "owner-test", projectID: "wilted-test", producerID: "mac-test",
            feedID: firstID.rawValue, epoch: 1
        )
        let firstSnapshot = try Self.emptyAuthority(scope: firstScope)
        let transport = WiltedMacCloudFixtureTransport(entries: [], failIntents: false)
        let session = CloudSession(
            mode: .synthetic, keyStore: WiltedMacCloudFixtureKeyStore(),
            identityTokenStore: WiltedMacCloudFixtureTokenStore(), transport: transport
        )
        let delivery = CloudDelivery(
            session: session, scope: firstScope,
            storageDirectory: root.appendingPathComponent("cloud-cache", isDirectory: true)
        )
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: root,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url, preparationAuthorityEnvironment: environment)
                let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
                for (feedID, url) in [(firstID, firstURL), (secondID, secondURL)] {
                    try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: url,
                                                           title: "Synthetic feed", createdAt: created))
                    try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                }
                let journal = try PreparationAuthorityJournal(
                    phase: .activeCloud, scope: firstScope, transferID: "cloud-first-transfer",
                    snapshot: firstSnapshot
                )
                let journals = try await store.preparationAuthorityJournalStore(for: firstID)
                try journals.save(journal, expectedGeneration: 0)
                return store
            },
            cloudDelivery: delivery,
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: secondURL, feedID: secondID, episodeIDs: [],
            globalDefaults: .standard, removeAds: true, timezone: "UTC",
            offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let transfer = MacAuthorityReturnTransport(snapshot: firstSnapshot)
        do {
            _ = try await model.beginCloudPreparationAuthority(
                scope: try PreparationAuthorityScope(
                    ownerID: "owner-test", projectID: "wilted-test", producerID: "mac-test",
                    feedID: secondID.rawValue, epoch: 0
                ), consent: consent, transport: transfer
            )
            XCTFail("a second feed must not overwrite the active cloud binding")
        } catch {
            XCTAssertEqual(error as? PreparationAuthorityError, .competingProducer)
        }
        let transferRequests = await transfer.requestCount()
        XCTAssertEqual(transferRequests, 0)
        let store = try XCTUnwrap(model.store)
        let secondJournal = try await store.preparationAuthorityJournalStore(for: secondID)
        XCTAssertNil(try secondJournal.load())
    }

    func testCloudRetryDrainsOfflineIntentOnceAndImportsItsReceipt() async throws {
        let feedURL = URL(string: "https://feeds.example.test/cloud-larder.xml")!
        let entry = try makeWiltedMacCloudEntry(feedURL: feedURL, guid: "offline-retry", title: "Offline retry")
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry], failIntents: true)
        let row = try XCTUnwrap(rig.row(entry.entryID))

        let saved = await rig.model.queueCloudListenerAction(row, kind: .removed)
        XCTAssertTrue(saved, "the row hides after its intent is durably queued even when offline")
        let queued = try await rig.delivery.pendingIntents()
        XCTAssertEqual(queued.map(\.revisionID), [entry.revisionID])
        XCTAssertTrue(rig.model.cloudHiddenEpisodeIDs.contains(entry.entryID.rawValue))
        let failedAttemptCount = await rig.transport.intentRequestCount()
        XCTAssertEqual(failedAttemptCount, 1)

        await rig.model.refreshCloudLarder()
        XCTAssertEqual(rig.model.cloudOperationMessage,
                       "Cloud actions stay saved on this Mac. Retry to check delivery.")
        let offlineRetryCount = await rig.transport.intentRequestCount()
        XCTAssertEqual(offlineRetryCount, 2)

        await rig.transport.setIntentFailure(false)
        await rig.model.refreshCloudLarder()
        let deliveredAttemptCount = await rig.transport.intentRequestCount()
        XCTAssertEqual(deliveredAttemptCount, 3, "reconnect sends the durable operation and receives one acceptance")
        XCTAssertNil(rig.model.cloudOperationMessage, "a receipt refresh clears the delivery retry status")
        let receipts = try await rig.delivery.cachedReceipts()
        XCTAssertEqual(receipts.receipts.map(\.kind), [.removed])
        XCTAssertEqual(receipts.receipts.first?.entryID, entry.entryID)
        let remaining = try await rig.delivery.pendingIntents()
        XCTAssertEqual(remaining.count, 0)
        XCTAssertTrue(rig.model.cloudHiddenEpisodeIDs.contains(entry.entryID.rawValue))

        await rig.model.refreshCloudLarder()
        let retryCount = await rig.transport.intentRequestCount()
        XCTAssertEqual(retryCount, 3, "a receipt already imported from the server is never replayed")
    }

    func testHandoffPublishesAndAcknowledgesOnlyCatalogMatchingCloudProgress() async throws {
        let feedURL = URL(string: "https://feeds.example.test/cloud-larder.xml")!
        let entry = try makeWiltedMacCloudEntry(feedURL: feedURL, guid: "cloud-progress", title: "Cloud progress")
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        let at = Date(timeIntervalSince1970: 1_700_000_100)
        let phonePosition = try DevicePlaybackPosition(
            deviceID: "iphone-fixture", entryID: entry.entryID, revision: entry.revisionID,
            positionSeconds: 42, rate: 1, isPlaying: false, epoch: rig.scope.epoch, publishedAt: at
        )
        _ = try await rig.delivery.storePlaybackProgress(phonePosition)

        let store = try XCTUnwrap(rig.model.store)
        let player = WiltedMacModelHandoffPlayer(
            model: rig.model, audio: WiltedMacLocalReadyAudioSource(store: store)
        )
        let server = InMemoryLibraryServer(writerDeviceID: "mac-cloud-fixture")
        let coordinator = HandoffCoordinator(
            transport: InMemoryLibraryTransport(deviceID: "mac-cloud-fixture", server: server),
            deviceID: "mac-cloud-fixture"
        )
        let handoff = WiltedMacHandoffController(
            coordinator: coordinator, player: player, deviceID: "mac-cloud-fixture"
        )
        await handoff.tickRound()

        let published = try await InMemoryLibraryTransport(deviceID: "reader", server: server)
            .fetchDeviceRecords()
        let macRecord = try XCTUnwrap(published.progress.first { $0.record.deviceID == "mac-cloud-fixture" })
        XCTAssertEqual(macRecord.record.entryID, entry.entryID)
        XCTAssertEqual(macRecord.record.revision, entry.revisionID)
        XCTAssertEqual(macRecord.record.positionSeconds, 42)
        let afterPublish = try await rig.delivery.pendingPlaybackProgress()
        XCTAssertTrue(afterPublish.isEmpty,
                      "the exact cloud checkpoint clears only after HandoffCoordinator publishes it")

        let stalePhonePosition = try DevicePlaybackPosition(
            deviceID: "iphone-fixture", entryID: entry.entryID, revision: entry.revisionID,
            positionSeconds: 88, rate: 1, isPlaying: false, epoch: rig.scope.epoch,
            publishedAt: at.addingTimeInterval(20)
        )
        _ = try await rig.delivery.storePlaybackProgress(stalePhonePosition)
        let replacement = try entry.replacingAudio(Data(repeating: 0x61, count: entry.audio.count))
        await rig.transport.publish(replacement)
        await rig.model.refreshCloudLarder()
        let staleProjection = await player.storedPositions()
        XCTAssertTrue(staleProjection.isEmpty, "the adapter refuses a cloud checkpoint for a stale revision")
        for _ in 0..<WiltedMacHandoffController.storedPositionRefreshRounds {
            await handoff.tickRound()
        }

        let stillPending = try await rig.delivery.pendingPlaybackProgress()
        XCTAssertEqual(stillPending.map(\.revisionID), [entry.revisionID],
                       "a checkpoint for a superseded revision stays durable for explicit resolution")
        let afterReplacement = try await InMemoryLibraryTransport(deviceID: "reader", server: server)
            .fetchDeviceRecords()
        let unchanged = try XCTUnwrap(afterReplacement.progress.first {
            $0.record.deviceID == "mac-cloud-fixture" && $0.record.entryID == entry.entryID
        })
        XCTAssertEqual(unchanged.record.revision, entry.revisionID)
        XCTAssertEqual(unchanged.record.positionSeconds, 42,
                       "the stale checkpoint must not be relabeled or sent against a replacement")
        await handoff.stop()
    }

    private static func makeModel(
        root: URL, environment: PreparationAuthorityStoreEnvironment,
        feedURL: URL, feedID: ItemID, episode: PodcastEpisode,
        scope: PreparationAuthorityScope, authority: PreparationAuthoritySnapshot,
        session: CloudSession, cacheDirectory: URL, delivery: CloudDelivery
    ) async throws -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: root,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url, preparationAuthorityEnvironment: environment)
                let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
                try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL,
                                                       title: "Synthetic handback", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await store.save(episode: episode)
                let journal = try PreparationAuthorityJournal(
                    phase: .activeCloud, scope: scope, transferID: "cloud-handback-transfer", snapshot: authority
                )
                let journalStore = try await store.preparationAuthorityJournalStore(for: feedID)
                try journalStore.save(journal, expectedGeneration: 0)
                return store
            },
            cloudDelivery: delivery,
            cloudDeliveryFactory: { scope in
                CloudDelivery(session: session, scope: scope, storageDirectory: cacheDirectory)
            },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return model
    }

    private static func episode(
        entry: WiltedMacCloudMediaFixture, feedURL: URL, feedID: ItemID
    ) throws -> PodcastEpisode {
        let enclosure = URL(string: "https://media.example.test/cloud-fixture/\(entry.guid).mp3")!
        let published = Timestamp(Date(timeIntervalSince1970: 1_700_000_000 + Double(entry.order) / 1_000))
        return try PodcastEpisode(
            itemID: entry.entryID, feedID: feedID, feedURL: feedURL, rssGUID: entry.guid,
            title: entry.title, publishedTime: published, enclosureURL: enclosure,
            enclosureMediaType: "audio/mpeg", enclosureByteCount: Int64(entry.audio.count),
            durationSeconds: 120, createdAt: published
        )
    }

    private static func authority(
        scope: PreparationAuthorityScope, episode: PodcastEpisode, revisionID: RevisionID
    ) throws -> PreparationAuthoritySnapshot {
        let date = episode.publishedTime?.date.timeIntervalSince1970 ?? 0
        let metadata = try PreparationAuthorityEpisode(
            episodeID: episode.itemID.rawValue,
            fingerprint: MediaHash.sha256(text: PodcastEpisodeIdentityMatcher.normalizedTitle(episode.title)),
            publishedAtMilliseconds: Int64((date * 1_000).rounded()),
            durationMilliseconds: Int64(((episode.durationSeconds ?? 0) * 1_000).rounded()),
            byteCount: episode.enclosureByteCount, eligibility: .eligible, decision: .keep,
            duplicateState: .none, duplicateMembers: [], preparedRevisionID: revisionID.rawValue
        )
        let policy = try PreparationAuthorityPolicy(
            autoKeep: false, autoDownload: false, autoPrepare: false, keptLimit: nil,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        return try PreparationAuthoritySnapshot(scope: scope, records: [
            .episode(metadata), .cursor(try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)),
            .policy(policy),
        ])
    }

    private static func emptyAuthority(scope: PreparationAuthorityScope) throws -> PreparationAuthoritySnapshot {
        let policy = try PreparationAuthorityPolicy(
            autoKeep: false, autoDownload: false, autoPrepare: false, keptLimit: nil,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        return try PreparationAuthoritySnapshot(scope: scope, records: [
            .cursor(try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)), .policy(policy),
        ])
    }
}

private struct CloudHandbackCountingRunner: PodcastPipelineRunning {
    let counter: DownloadAttemptCounter

    func run(
        request: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        counter.increment()
        throw CancellationError()
    }
}

private actor MacCloudRequestCounter: CloudRequestTransport {
    private let base: WiltedMacCloudFixtureTransport
    private var calls = 0

    init(base: WiltedMacCloudFixtureTransport) { self.base = base }
    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        calls += 1
        return try await base.send(request)
    }
    func resetCount() { calls = 0 }
    func requestCount() -> Int { calls }
}

private actor MacAuthorityReturnTransport: PreparationAuthorityTransport {
    private let snapshot: PreparationAuthoritySnapshot
    private var requests = 0

    init(snapshot: PreparationAuthoritySnapshot) { self.snapshot = snapshot }

    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        requests += 1
        switch request.operation {
        case .beginReturn:
            let state = try PreparationAuthorityState(
                scope: request.scope, phase: .frozenToLocal, transferID: request.transferID,
                journalID: request.journalID, journalGeneration: request.journalGeneration,
                snapshotDigest: snapshot.digest, snapshotCount: snapshot.recordCount
            )
            return try PreparationAuthorityReply(accepted: true, state: state, snapshot: snapshot)
        case .finishReturn:
            let state = try PreparationAuthorityState(
                scope: request.scope.advancingEpoch(), phase: .local,
                journalID: request.journalID, journalGeneration: (request.journalGeneration ?? 0) + 1
            )
            return try PreparationAuthorityReply(accepted: true, state: state)
        default:
            throw PreparationAuthorityError.invalidSnapshot
        }
    }

    func requestCount() -> Int { requests }
}
