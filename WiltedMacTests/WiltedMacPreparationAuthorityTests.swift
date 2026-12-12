import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacPreparationAuthorityTests: XCTestCase {
    func testMacAuthorityOptInAndAcknowledgedHandbackUseTheBoundStore() async throws {
        let feedURL = URL(string: "https://feeds.example.org/mac-authority/feed.xml")!
        let (model, _, root) = try await makeModel(heldURLs: [], feedURLs: [feedURL], documents: [:])
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }

        let store = try XCTUnwrap(model.store)
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let mediaURL = URL(string: "https://media.example.org/mac-authority/one.mp3")!
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let episode = try PodcastEpisode(
            itemID: ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "one", enclosureURL: mediaURL),
            feedID: feedID, feedURL: feedURL, rssGUID: "one", title: "One synthetic episode",
            publishedTime: Timestamp(origin), enclosureURL: mediaURL, enclosureMediaType: "audio/mpeg",
            enclosureByteCount: 1_024, durationSeconds: 60, createdAt: Timestamp(origin)
        )
        try await store.save(episode: episode)
        await model.reloadLibraryRowsForTesting()

        // These completed handles intentionally remain installed on the model.
        // The handoff must not treat their non-nil references as pending work.
        await model.bootstrapRecoveryTask?.value
        await model.manualCompletionRecoveryTask?.value

        // A completed per-episode handle must be drained, and a replacement
        // installed while awaiting it must be picked up by the bounded recheck.
        let episodeKey = episode.itemID.rawValue
        model.podcastPreparationTasks[episodeKey] = Task { @MainActor in
            await Task.yield()
            model.podcastPreparationTasks[episodeKey] = Task {}
        }
        model.preparationTask = Task {}
        model.podcastRefreshTask = Task {}
        model.bootstrapRecoveryTask = Task {}
        model.manualCompletionRecoveryTask = Task {}
        await model.preparationTask?.value
        await model.podcastRefreshTask?.value
        await model.bootstrapRecoveryTask?.value
        await model.manualCompletionRecoveryTask?.value

        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "wilted-test",
                                                  producerID: "mac-test", feedID: feedID.rawValue, epoch: 0)
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: feedURL, feedID: feedID, episodeIDs: [episode.itemID],
            globalDefaults: .standard, removeAds: true, timezone: "UTC",
            offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let transport = InMemoryMacAuthorityTransport()
        let activeScope = try await model.beginCloudPreparationAuthority(scope: scope, consent: consent,
                                                                         transport: transport)
        XCTAssertNil(model.podcastPreparationTasks[episodeKey])
        XCTAssertEqual(activeScope.epoch, 1)
        XCTAssertNotNil(model.preparationTask)
        XCTAssertNotNil(model.podcastRefreshTask)
        XCTAssertNotNil(model.bootstrapRecoveryTask)
        XCTAssertNotNil(model.manualCompletionRecoveryTask)
        do {
            try await store.requirePodcastFeedLocalAdmission(feedID: feedID)
            XCTFail("Local admission must remain frozen while cloud authority is active")
        } catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }

        let localScope = try await model.returnCloudPreparationAuthorityToLocal(feedID: feedID,
                                                                                transport: transport)
        XCTAssertEqual(localScope.epoch, 2)
        try await store.requirePodcastFeedLocalAdmission(feedID: feedID)
        let supplemental = try await model.confirmedCloudPreparationSupplement(for: feedID)
        XCTAssertEqual(supplemental?.scope, activeScope)
        XCTAssertEqual(supplemental?.records.first(where: { $0.id == episode.itemID.rawValue })?.episode?.fingerprint,
                       MediaHash.sha256(text: "one synthetic episode"))
    }

    func testInvalidCloudProofIdentityLeavesLocalAdmissionOpenWithoutSending() async throws {
        let feedURL = URL(string: "https://feeds.example.org/mac-authority/invalid-owner.xml")!
        let (model, _, root) = try await makeModel(heldURLs: [], feedURLs: [feedURL], documents: [:])
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        let store = try XCTUnwrap(model.store)
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let invalidScopeData = Data("""
        {"ownerID":"owner fixture","projectID":"project-test","producerID":"mac-test","feedID":"\(feedID.rawValue)","epoch":0,"protocolVersion":1}
        """.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(PreparationAuthorityScope.self, from: invalidScopeData))
        let transport = InMemoryMacAuthorityTransport()
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: feedURL, feedID: feedID, episodeIDs: [],
            globalDefaults: .standard, removeAds: true, timezone: "UTC",
            offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let wrongScope = try PreparationAuthorityScope(
            ownerID: "owner-test", projectID: "project-test", producerID: "mac-test",
            feedID: "another-valid-feed", epoch: 0
        )
        do {
            _ = try await model.beginCloudPreparationAuthority(scope: wrongScope, consent: consent,
                                                               transport: transport)
            XCTFail("a valid scope for another feed must be refused before transfer")
        } catch { XCTAssertEqual(error as? PreparationAuthorityError, .wrongScope) }
        let requests = await transport.requestCount()
        XCTAssertEqual(requests, 0)
        let journal = try await store.preparationAuthorityJournalStore(for: feedID)
        XCTAssertNil(try journal.load(), "wrong-feed scope must fail before journal persistence")
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.url.path),
                       "wrong-feed scope must not create a journal sidecar")
        try await store.requirePodcastFeedLocalAdmission(feedID: feedID)
    }

    func testRetirementFollowUpKeepsFailureBesideLaterStatusAndPreservesSuccessOrder() {
        let previous = "Finishing the current episode…"
        let later = "Saved the next episode."
        let failure = WiltedMacModel.PodcastRetirementOutcome(
            message: "The library completion was not saved for Current episode.", succeeded: false
        )
        XCTAssertEqual(
            WiltedMacModel.statusAfterRetirementOutcome(
                failure, previousMessage: previous, currentMessage: later
            ),
            "Saved the next episode. The library completion was not saved for Current episode."
        )
        let success = WiltedMacModel.PodcastRetirementOutcome(message: "Finished Current episode.", succeeded: true)
        XCTAssertEqual(
            WiltedMacModel.statusAfterRetirementOutcome(
                success, previousMessage: previous, currentMessage: later
            ),
            later
        )
    }

    func testFrozenCompletionAndNaturalRetirementReportNotSavedAndKeepPlayback() async throws {
        let feedURL = URL(string: "https://feeds.example.org/mac-authority/completion.xml")!
        let (model, _, root) = try await makeModel(heldURLs: [], feedURLs: [feedURL], documents: [:])
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        let store = try XCTUnwrap(model.store)
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let mediaURL = URL(string: "https://media.example.org/mac-authority/completion.mp3")!
        let at = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let episode = try PodcastEpisode(
            itemID: ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "completion", enclosureURL: mediaURL),
            feedID: feedID, feedURL: feedURL, rssGUID: "completion", title: "Frozen completion",
            publishedTime: at, enclosureURL: mediaURL, enclosureMediaType: "audio/mpeg",
            enclosureByteCount: 100, durationSeconds: 60, createdAt: at
        )
        try await store.save(episode: episode)
        await model.reloadLibraryRowsForTesting()
        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "wilted-test",
                                                  producerID: "mac-test", feedID: feedID.rawValue, epoch: 0)
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: feedURL, feedID: feedID, episodeIDs: [episode.itemID],
            globalDefaults: .standard, removeAds: true, timezone: "UTC",
            offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        _ = try await model.beginCloudPreparationAuthority(
            scope: scope, consent: consent, transport: InMemoryMacAuthorityTransport()
        )

        let row = try XCTUnwrap(model.episodes.first { $0.id == episode.itemID.rawValue })
        model.skipEpisode(row)
        await WiltedMacHeadless.drainDecisions(model)
        XCTAssertTrue(model.podcastOperationMessage?.contains("was not saved as completed") == true)
        XCTAssertTrue(model.podcastOperationMessage?.contains("Return the feed to Local") == true)
        let afterSkip = try await store.podcastEpisode(for: episode.itemID)
        let listeningAfterSkip = try await store.listeningState(for: episode.itemID)
        XCTAssertNotNil(afterSkip)
        XCTAssertNil(listeningAfterSkip)

        let revisionID = try RevisionID(rawValue: "rev-synthetic-playback")
        let playback = try PlaybackState(
            itemID: episode.itemID, revisionID: revisionID, sessionID: "synthetic-session", sequence: 1,
            positionSeconds: 60, durationSeconds: 60, completed: true, intent: .progress,
            deviceID: "synthetic-mac", updatedAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_060))
        )
        let listening = PodcastListeningState(
            episodeID: episode.itemID, completedAt: playback.updatedAt,
            lastRevisionID: revisionID, updatedAt: playback.updatedAt
        )
        let playbackOutcome = try await store.save(playback: playback, listening: listening)
        XCTAssertEqual(playbackOutcome, .saved)
        model.currentPodcastEpisodeID = episode.itemID.rawValue
        model.isPodcastPlayback = true
        model.enqueueRetirement(of: episode.itemID)
        await model.libraryFollowUps.drain()
        XCTAssertTrue(model.podcastOperationMessage?.contains("library completion was not saved for Frozen completion") == true)
        XCTAssertFalse(model.podcastOperationMessage?.contains("Finished Frozen completion") == true)

        await model.retireFinishedEpisode()
        XCTAssertTrue(model.podcastOperationMessage?.contains("library completion was not saved for Frozen completion") == true)
        XCTAssertFalse(model.podcastOperationMessage?.contains("Finished Frozen completion") == true)
        let durablePlayback = try await store.playbackState(for: episode.itemID, revisionID: revisionID)
        let durableListening = try await store.listeningState(for: episode.itemID)
        let removal = try await store.removalKind(for: episode.itemID)
        XCTAssertEqual(durablePlayback, playback)
        XCTAssertEqual(durableListening, listening)
        XCTAssertNil(removal, "failed retirement must leave the playable local row intact")
    }

    func testAllHeldRefreshShowsPausedStatusWithoutLoadingFeed() async throws {
        let heldURL = URL(string: "https://feeds.example.test/held.xml")!
        let (model, loader, root) = try await makeModel(heldURLs: [heldURL], feedURLs: [heldURL], documents: [:])
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        model.startPodcastRefresh(urls: [heldURL], subscribing: false)
        await model.waitForPodcastOperations()

        let requests = await loader.requestedURLs()
        XCTAssertTrue(requests.isEmpty, "a held feed must stop before the network loader")
        XCTAssertEqual(model.podcastOperationMessage,
                       "This podcast feed is paused while cloud preparation holds it.")
    }

    func testMixedRefreshPublishesPausedStatusAfterAnotherFeedSucceeds() async throws {
        let heldURL = URL(string: "https://feeds.example.test/held-mixed.xml")!
        let localURL = URL(string: "https://feeds.example.test/local-mixed.xml")!
        let xml = "<rss><channel><title>Local feed</title><item><guid>fresh</guid><title>Fresh episode</title>"
            + "<pubDate>Mon, 29 Sep 2026 12:00:00 GMT</pubDate>"
            + "<enclosure url=\"https://media.example.test/fresh.mp3\" type=\"audio/mpeg\" />"
            + "</item></channel></rss>"
        let (model, loader, root) = try await makeModel(
            heldURLs: [heldURL], feedURLs: [heldURL, localURL], documents: [localURL: Data(xml.utf8)]
        )
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        model.startPodcastRefresh(urls: [heldURL, localURL], subscribing: false)
        await model.waitForPodcastOperations()

        let requests = await loader.requestedURLs()
        XCTAssertEqual(requests, [localURL], "only the Local feed should reach the loader")
        XCTAssertEqual(model.episodes.map(\.title), ["Fresh episode"])
        XCTAssertEqual(model.podcastOperationMessage,
                       "Some podcast feeds are paused while cloud preparation holds them.")
    }

    private func makeModel(
        heldURLs: Set<URL>, feedURLs: [URL], documents: [URL: Data]
    ) async throws -> (WiltedMacModel, AuthorityCountingPodcastFeedLoader, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-authority-test-mac-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        let feedIDs = try Dictionary(uniqueKeysWithValues: feedURLs.map { url in
            (url, try ItemID.derivePodcastFeed(from: url))
        })
        let loader = AuthorityCountingPodcastFeedLoader(documents: documents)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: root,
            storeBootstrap: { libraryURL in
                let store = try LocalLibraryStore(url: libraryURL, preparationAuthorityEnvironment: environment)
                let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
                for url in feedURLs {
                    let feedID = feedIDs[url]!
                    try await store.save(feed: PodcastFeed(
                        itemID: feedID, canonicalURL: url, title: url.lastPathComponent, createdAt: created
                    ))
                    try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                    guard heldURLs.contains(url) else { continue }
                    let scope = try PreparationAuthorityScope(
                        ownerID: "owner-test", projectID: "wilted-test", producerID: "mac-test",
                        feedID: feedID.rawValue, epoch: 0
                    )
                    let policy = try PreparationAuthorityPolicy(
                        autoKeep: false, autoDownload: false, autoPrepare: false, keptLimit: nil,
                        removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
                    )
                    let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
                    let snapshot = try PreparationAuthoritySnapshot(scope: scope,
                                                                    records: [.cursor(cursor), .policy(policy)])
                    let journal = try PreparationAuthorityJournal(
                        phase: .drainingLocal, scope: scope, transferID: "test-transfer", snapshot: snapshot
                    )
                    let journalStore = try PreparationAuthorityJournalStore(
                        libraryURL: libraryURL, feedID: feedID.rawValue, environment: environment
                    )
                    try journalStore.save(journal, expectedGeneration: 0)
                }
                return store
            },
            podcastFeedClient: PodcastFeedClient(loader: loader),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        return (model, loader, root)
    }
}

private actor AuthorityCountingPodcastFeedLoader: PodcastFeedLoading {
    private let documents: [URL: Data]
    private var requests: [URL] = []

    init(documents: [URL: Data]) { self.documents = documents }

    func requestedURLs() -> [URL] { requests }

    func load(_ url: URL, maximumBytes: Int) async throws -> PodcastFeedHTTPResponse {
        requests.append(url)
        guard let body = documents[url] else { throw URLError(.resourceUnavailable) }
        return PodcastFeedHTTPResponse(url: url, statusCode: 200, data: body)
    }
}

private actor InMemoryMacAuthorityTransport: PreparationAuthorityTransport {
    private var scope: PreparationAuthorityScope?
    private var journalID: String?
    private var transferID: String?
    private var generation: Int64 = 0
    private var snapshot: PreparationAuthoritySnapshot?
    private var requests = 0

    func requestCount() -> Int { requests }

    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        requests += 1
        switch request.operation {
        case .beginOptIn:
            guard let snapshot = request.snapshot, let journalID = request.journalID,
                  let transferID = request.transferID, let generation = request.journalGeneration else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            self.scope = request.scope
            self.journalID = journalID
            self.transferID = transferID
            self.generation = generation
            self.snapshot = snapshot
            return try Self.reply(phase: .frozenToCloud, scope: request.scope, journalID: journalID,
                                  transferID: transferID, generation: generation, snapshot: snapshot)

        case .activateOptIn:
            guard let current = self.snapshot, let journalID, let transferID,
                  let requestGeneration = request.journalGeneration,
                  request.snapshotDigest == current.digest, request.snapshotCount == current.recordCount else {
                throw PreparationAuthorityError.snapshotMismatch
            }
            let activeScope = try request.scope.advancingEpoch()
            let activeSnapshot = try current.rebinding(to: activeScope)
            self.scope = activeScope
            self.generation = requestGeneration + 1
            self.snapshot = activeSnapshot
            return try Self.reply(phase: .activeCloud, scope: activeScope, journalID: journalID,
                                  transferID: transferID, generation: self.generation, snapshot: activeSnapshot)

        case .beginReturn:
            guard let current = self.snapshot, let journalID, let transferID,
                  let generation = request.journalGeneration, request.scope == scope else {
                throw PreparationAuthorityError.staleEpoch
            }
            self.generation = generation
            return try Self.reply(phase: .frozenToLocal, scope: request.scope, journalID: journalID,
                                  transferID: transferID, generation: generation, snapshot: current,
                                  includeSnapshot: true)

        case .finishReturn:
            guard let journalID, let transferID, request.transferID == transferID,
                  let generation = request.journalGeneration, let requestSnapshot = request.snapshot,
                  request.scope == scope else {
                throw PreparationAuthorityError.staleEpoch
            }
            self.snapshot = requestSnapshot
            let localScope = try request.scope.advancingEpoch()
            self.scope = localScope
            self.generation = generation + 1
            let state = try PreparationAuthorityState(scope: localScope, phase: .local,
                                                      journalID: journalID, journalGeneration: self.generation)
            return try PreparationAuthorityReply(accepted: true, state: state)

        case .status, .claim, .publish, .abandonClaim:
            throw PreparationAuthorityError.serverRejected("unsupported_test_operation")
        }
    }

    private static func reply(
        phase: PreparationAuthorityPhase, scope: PreparationAuthorityScope, journalID: String,
        transferID: String, generation: Int64, snapshot: PreparationAuthoritySnapshot,
        includeSnapshot: Bool = false
    ) throws -> PreparationAuthorityReply {
        let state = try PreparationAuthorityState(
            scope: scope, phase: phase, transferID: transferID, journalID: journalID,
            journalGeneration: generation, snapshotDigest: snapshot.digest, snapshotCount: snapshot.recordCount
        )
        return try PreparationAuthorityReply(accepted: true, state: state,
                                             snapshot: includeSnapshot ? snapshot : nil)
    }
}
