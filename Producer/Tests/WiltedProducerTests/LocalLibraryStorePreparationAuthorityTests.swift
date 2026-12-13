import Foundation
import SwiftData
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

extension LocalLibraryStoreTests {
    func testSyntheticFixtureLabelsRequireExplicitOptInAndSyntheticStore() async throws {
        let url = URL(string: "https://feeds.example.org/authority/fixture-labels.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: url)
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: url, feedID: feedID, episodeIDs: [],
            globalDefaults: .standard, removeAds: true, timezone: "UTC",
            offPeakStartMinute: nil, offPeakEndMinute: nil,
            syntheticFixtureLabelsApproved: true
        )
        let root = OwnedTestTemp.root.appendingPathComponent(
            "wilted-production-label-fence-\(UUID().uuidString.lowercased())", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        let scope = try PreparationAuthorityScope(
            ownerID: "owner-test", projectID: "project-test", producerID: "mac-test",
            feedID: feedID.rawValue, epoch: 0
        )

        do {
            _ = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
            XCTFail("fixture-label approval must remain behind the isolated synthetic-store fence")
        } catch {
            XCTAssertEqual(error as? PreparationAuthorityError, .activeStoreCannotUseSyntheticTransfer)
        }
    }

    func testPreparationConsentRejectsPrivateCredentialAndAmbiguousFeeds() throws {
        let feedID = try ItemID(rawValue: "synthetic-public-feed")
        let denied = [
            "http://feeds.example.org/feed.xml",
            "https://127.0.0.1/feed.xml",
            "https://2130706433/feed.xml",
            "https://0x7f000001/feed.xml",
            "https://[::1]/feed.xml",
            "https://localhost/feed.xml",
            "https://private.localhost/feed.xml",
            "https://service.internal/feed.xml",
            "https://service.home.arpa/feed.xml",
            "https://feeds.example.org/token/abc123/feed.xml",
            "https://feeds.example.org/access_token/abc123/feed.xml",
            "https://feeds.example.org/token=example/feed.xml",
            "https://feeds.example.org/api-key/example/feed.xml",
            "https://feeds.example.org/feed.xml?access_token=abc123",
            "https://feeds.example.org:/feed.xml",
            "https://feeds.example.org:8443/feed.xml",
            "https://user:password@feeds.example.org/feed.xml",
            "https://еxample.org/feed.xml",
            "https://feeds%2eexample.org/feed.xml",
            "https://feeds.example.org/%2e%2e/secret/feed.xml",
            "https://feeds.example.org/feed%3fsecret.xml",
            "https://feeds.example.org/feed%23secret.xml",
            "https://feeds.example.org/feed.xml#fragment",
            "https://feeds.example.org/private-feed/x.xml",
            "https://feeds.example.org/myapikey/x.xml",
            "https://feeds.example.org/%70rivate-feed/x.xml",
            "https://feeds.example.org/a%70ikey/file.xml",
            "https://feeds.example.org/p%61ssword.xml",
            "https://feeds.example.org/the-secret-history/feed.xml",
        ]

        for value in denied {
            let url = try XCTUnwrap(URL(string: value), "Foundation refused test URL: \(value)")
            XCTAssertThrowsError(try PreparationAuthorityFeedConsent(
                ownerConfirmedPublicFeedURL: url, feedID: feedID, episodeIDs: [],
                globalDefaults: .standard, removeAds: false, timezone: "UTC",
                offPeakStartMinute: nil, offPeakEndMinute: nil
            ), value) { error in
                XCTAssertEqual(error as? PreparationAuthorityError, .invalidScope)
            }
        }

        XCTAssertNoThrow(try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: URL(string: "https://feeds.example.org/authority/feed.xml")!,
            feedID: feedID, episodeIDs: [], globalDefaults: .standard, removeAds: false,
            timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        ))
        for path in ["open-history/feed.xml", "keynote/talk.xml"] {
            let url = try XCTUnwrap(URL(string: "https://feeds.example.org/\(path)"),
                                    "Foundation refused positive test URL: \(path)")
            XCTAssertNoThrow(try PreparationAuthorityFeedConsent(
                ownerConfirmedPublicFeedURL: url, feedID: feedID, episodeIDs: [],
                globalDefaults: .standard, removeAds: false, timezone: "UTC",
                offPeakStartMinute: nil, offPeakEndMinute: nil
            ), path)
        }
    }

    func testConsentedSnapshotIsFeedExactAnonymousAndCarriesExclusions() async throws {
        let root = OwnedTestTemp.root
            .appendingPathComponent("wilted-authority-test-producer-capture-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryURL = root.appendingPathComponent("library.sqlite")
        let store = try LocalLibraryStore(url: libraryURL, preparationAuthorityEnvironment: environment)
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let publicURL = URL(string: "https://feeds.example.org/authority/feed.xml")!
        let (feed, episodes) = try episodes(feedURL: publicURL, origin: origin, daysAgo: [1, 2, 3])
        try await store.save(feed: feed)
        try await store.save(subscription: PodcastSubscription(feedID: feed.itemID, subscribedAt: Timestamp(origin)))
        try await store.savePodcastEpisodes(episodes, admission: .backfill)
        let finishedAt = Timestamp(origin.addingTimeInterval(100))
        let removedAt = Timestamp(origin.addingTimeInterval(110))
        let keepAt = Timestamp(origin.addingTimeInterval(120))
        _ = try await store.manuallyCompleteEpisodes([episodes[0].itemID], at: finishedAt, localNow: finishedAt.date)
        _ = try await store.dismissPodcastEpisode(episodes[1].itemID, at: removedAt)
        _ = try await store.admitEpisode(EpisodeDecisionRecord(
            episodeID: episodes[2].itemID, decision: .keep, source: .manual, decidedAt: keepAt
        ))

        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "project-test",
                                                  producerID: "mac-test", feedID: feed.itemID.rawValue, epoch: 0)
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: publicURL, feedID: feed.itemID,
            episodeIDs: Set(episodes.map(\.itemID)), globalDefaults: .standard,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let snapshot = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
        let defaultPolicy = try XCTUnwrap(snapshot.records.first(where: { $0.kind == .policy })?.policy)
        XCTAssertNil(defaultPolicy.adFree)
        XCTAssertNil(defaultPolicy.removeSelfPromotion)
        XCTAssertNil(defaultPolicy.cloudLabellingApproved)
        XCTAssertNil(defaultPolicy.cloudLabelProvider,
                     "ordinary consent never infers synthetic labels from removeAds")

        let fixtureLabelsConsent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: publicURL, feedID: feed.itemID,
            episodeIDs: Set(episodes.map(\.itemID)), globalDefaults: .standard,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil,
            syntheticFixtureLabelsApproved: true
        )
        let fixtureLabelsSnapshot = try await store.capturePreparationAuthoritySnapshot(
            scope: scope, consent: fixtureLabelsConsent
        )
        let fixtureLabelsPolicy = try XCTUnwrap(
            fixtureLabelsSnapshot.records.first(where: { $0.kind == .policy })?.policy
        )
        XCTAssertEqual(fixtureLabelsPolicy.adFree, false)
        XCTAssertEqual(fixtureLabelsPolicy.removeSelfPromotion, false)
        XCTAssertEqual(fixtureLabelsPolicy.cloudLabellingApproved, true)
        XCTAssertEqual(fixtureLabelsPolicy.cloudLabelProvider, "fixture")
        XCTAssertThrowsError(try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: publicURL, feedID: feed.itemID,
            episodeIDs: Set(episodes.map(\.itemID)), globalDefaults: .standard,
            removeAds: false, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil,
            syntheticFixtureLabelsApproved: true
        )) { error in
            XCTAssertEqual(error as? PreparationAuthorityError, .invalidSnapshot)
        }

        let rows = Dictionary(uniqueKeysWithValues: snapshot.records.compactMap { record in
            record.episode.map { ($0.episodeID, $0) }
        })
        XCTAssertEqual(Set(rows.keys), Set(episodes.map { $0.itemID.rawValue }))
        XCTAssertEqual(rows[episodes[0].itemID.rawValue]?.eligibility, .excluded)
        XCTAssertEqual(rows[episodes[1].itemID.rawValue]?.eligibility, .excluded)
        XCTAssertEqual(rows[episodes[2].itemID.rawValue]?.eligibility, .eligible)
        XCTAssertEqual(rows[episodes[2].itemID.rawValue]?.decision, .keep)
        let normalizedTitle = PodcastEpisodeIdentityMatcher.normalizedTitle(episodes[2].title)
        XCTAssertEqual(rows[episodes[2].itemID.rawValue]?.fingerprint, MediaHash.sha256(text: normalizedTitle))

        let wire = String(decoding: try snapshot.wireData(), as: UTF8.self)
        for privateValue in [episodes[0].title, episodes[1].title, publicURL.absoluteString,
                             "completedAt", "removalKind", "dismissedAt", "listenedSeconds"] {
            XCTAssertFalse(wire.localizedCaseInsensitiveContains(privateValue))
        }

        let incompleteConsent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: publicURL, feedID: feed.itemID,
            episodeIDs: Set(episodes.dropFirst().map(\.itemID)), globalDefaults: .standard,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        do {
            _ = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: incompleteConsent)
            XCTFail("consent must bind the complete selected-feed membership")
        } catch { XCTAssertEqual(error as? PreparationAuthorityError, .invalidSnapshot) }
    }

    func testHeldDuplicateCaptureAndConfirmedHandbackKeepCloudIdentitySupplemental() async throws {
        let root = OwnedTestTemp.root
            .appendingPathComponent("wilted-authority-test-producer-handback-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryURL = root.appendingPathComponent("library.sqlite")
        var store: LocalLibraryStore? = try LocalLibraryStore(url: libraryURL, preparationAuthorityEnvironment: environment)
        let localStore = try XCTUnwrap(store)
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let publicURL = URL(string: "https://feeds.example.org/authority/duplicates.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: publicURL)
        let feed = try PodcastFeed(itemID: feedID, canonicalURL: publicURL, title: "Synthetic feed",
                                   author: nil, artworkURL: nil, createdAt: Timestamp(origin))
        try await localStore.save(feed: feed)
        try await localStore.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: Timestamp(origin)))
        func makeEpisode(_ guid: String, _ published: Date) throws -> PodcastEpisode {
            let enclosure = URL(string: "https://media.example.org/\(guid).mp3")!
            return try PodcastEpisode(
                itemID: ItemID.derivePodcastEpisode(feedURL: publicURL, rssGUID: guid, enclosureURL: enclosure),
                feedID: feedID, feedURL: publicURL, rssGUID: guid, title: "Security Now 42: Stable title",
                publishedTime: Timestamp(published), enclosureURL: enclosure, enclosureMediaType: "audio/mpeg",
                enclosureByteCount: 1_000, durationSeconds: 3_600, createdAt: Timestamp(origin)
            )
        }
        let original = try makeEpisode("original", origin)
        let held = try makeEpisode("lookalike", origin.addingTimeInterval(30))
        try await localStore.save(episode: original)
        _ = try await localStore.admitPodcastEpisodes([held], admission: .incremental, claimingNewest: 5)
        let heldIDs = try await localStore.podcastEpisodeIdentityReviewHeldIDs(in: feedID)
        XCTAssertEqual(heldIDs, [held.itemID])

        let localScope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "project-test",
                                                       producerID: "mac-test", feedID: feedID.rawValue, epoch: 0)
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: publicURL, feedID: feedID,
            episodeIDs: [original.itemID, held.itemID], globalDefaults: .standard,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let completion = try await localStore.manuallyCompleteEpisodes(
            [original.itemID], at: Timestamp(origin.addingTimeInterval(40)),
            localNow: origin.addingTimeInterval(40), undoDuration: 300
        )
        let completionID = try XCTUnwrap(completion.operationID)
        let captured = try await localStore.capturePreparationAuthoritySnapshot(scope: localScope, consent: consent)
        let heldRow = try XCTUnwrap(captured.records.first(where: { $0.id == held.itemID.rawValue })?.episode)
        XCTAssertEqual(captured.records.first(where: { $0.id == original.itemID.rawValue })?.episode?.eligibility, .excluded)
        XCTAssertEqual(heldRow.duplicateState, .held)
        XCTAssertEqual(heldRow.duplicateMembers, [original.itemID.rawValue, held.itemID.rawValue].sorted())

        let activeScope = try localScope.advancingEpoch()
        let activeSnapshot = try captured.rebinding(to: activeScope)
        func prepared(_ row: PreparationAuthorityEpisode, revisionID: String) throws -> PreparationAuthorityEpisode {
            try PreparationAuthorityEpisode(
                episodeID: row.episodeID, fingerprint: row.fingerprint,
                publishedAtMilliseconds: row.publishedAtMilliseconds,
                durationMilliseconds: row.durationMilliseconds, byteCount: row.byteCount,
                eligibility: row.eligibility, decision: row.decision,
                duplicateState: row.duplicateState, duplicateMembers: row.duplicateMembers,
                preparedRevisionID: revisionID
            )
        }
        let cloudPriorRevisionID = "rev-cloud-original"
        let cloudHeldRevisionID = "rev-cloud-held"
        let cloudOriginal = try prepared(
            XCTUnwrap(activeSnapshot.records.first(where: { $0.id == original.itemID.rawValue })?.episode),
            revisionID: cloudPriorRevisionID
        )
        let cloudHeld = try prepared(
            XCTUnwrap(activeSnapshot.records.first(where: { $0.id == held.itemID.rawValue })?.episode),
            revisionID: cloudHeldRevisionID
        )
        let returnedRows = try activeSnapshot.records.map { record -> PreparationAuthoritySnapshotRecord in
            guard let episode = record.episode else { return record }
            if episode.episodeID == original.itemID.rawValue { return .episode(cloudOriginal) }
            if episode.episodeID == held.itemID.rawValue { return .episode(cloudHeld) }
            return record
        }
        let cloudOnlyID = try ItemID(rawValue: "cloud-only-episode")
        let cloudOnly = try PreparationAuthorityEpisode(
            episodeID: cloudOnlyID.rawValue, fingerprint: MediaHash.sha256(text: "cloud-only"),
            publishedAtMilliseconds: 1_700_000_100_000, durationMilliseconds: 45_000,
            byteCount: 900, eligibility: .eligible, decision: .undecided,
            duplicateState: .none, duplicateMembers: []
        )
        let returned = try PreparationAuthoritySnapshot(
            scope: activeScope, records: returnedRows + [.episode(cloudOnly)]
        )
        try await localStore.validatePreparationAuthorityHandback(returned)
        let cloudEpisodeBeforeAck = try await localStore.podcastEpisode(for: cloudOnlyID)
        XCTAssertNil(cloudEpisodeBeforeAck)
        let before = try await localStore.inspect()

        let journal = try await localStore.preparationAuthorityJournalStore(for: feedID)
        let active = try PreparationAuthorityJournal(phase: .activeCloud, scope: activeScope,
                                                      transferID: "synthetic-transfer", snapshot: activeSnapshot)
        try journal.save(active, expectedGeneration: 0)
        let returning = try active.advancing(to: .returningLocal)
        try journal.save(returning, expectedGeneration: active.generation)
        let applying = try returning.advancing(to: .applyingLocal, snapshot: returned)
        try journal.save(applying, expectedGeneration: returning.generation)
        let localScopeAfterReturn = try activeScope.advancingEpoch()
        try journal.removeAfterConfirmedLocal(applying.journalID, confirmedGeneration: applying.generation + 1,
                                              localScope: localScopeAfterReturn)
        store = nil

        let reopenedEnvironment = try PreparationAuthorityStoreEnvironment.openIsolatedSyntheticDirectory(at: root)
        let reopened = try LocalLibraryStore(url: libraryURL, preparationAuthorityEnvironment: reopenedEnvironment)
        let reopenedJournal = try await reopened.preparationAuthorityJournalStore(for: feedID)
        XCTAssertEqual(try reopenedJournal.confirmedSupplementalSnapshot(), returned)
        let after = try await reopened.inspect()
        XCTAssertEqual(after.revisionCount, before.revisionCount)
        let cloudEpisodeAfterAck = try await reopened.podcastEpisode(for: cloudOnlyID)
        XCTAssertNil(cloudEpisodeAfterAck, "cloud identities do not create SwiftData rows")
        let localEpisodesAfterAck = try await reopened.podcastEpisodes(for: feedID)
        XCTAssertEqual(Set(localEpisodesAfterAck.map(\.itemID)), [original.itemID, held.itemID])
        _ = try await reopened.undoManualCompletion(completionID, at: origin.addingTimeInterval(41))
        let audioDirectory = root.appendingPathComponent("synthetic-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        let audioURL = audioDirectory.appendingPathComponent("local-revision.m4a")
        let audioBytes = Data("new local revision".utf8)
        try audioBytes.write(to: audioURL)
        let audioHash = try MediaHash.sha256(fileAt: audioURL)
        let localRevisionID = try RevisionID.derive(
            podcastDownloadedAudioItemID: original.itemID, contentHash: audioHash
        )
        let localRevision = try AudioRevision(
            itemID: original.itemID, revisionID: localRevisionID, durationSeconds: 3_600,
            byteCount: Int64(audioBytes.count), contentHash: audioHash, mediaType: "audio/mpeg",
            createdAt: Timestamp(origin.addingTimeInterval(42)), schemaVersion: 3
        )
        let localTranscript = try Transcript(
            itemID: original.itemID, revisionID: localRevisionID, availability: .available,
            text: "Local transcript", updatedAt: Timestamp(origin.addingTimeInterval(42))
        )
        let localOutcome = PodcastPreparationOutcome(
            episodeID: original.itemID, revisionID: localRevisionID, policyDigest: "local-policy",
            pipelineFingerprint: nil, semanticVersion: PodcastPreparationPipeline.semanticVersion,
            producedAt: Timestamp(origin.addingTimeInterval(42))
        )
        try await reopened.saveReadyRevision(localRevision, mediaURL: audioURL,
                                             transcript: localTranscript, outcome: localOutcome)

        let nextConsent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: publicURL, feedID: feedID,
            episodeIDs: [original.itemID, held.itemID, cloudOnlyID], globalDefaults: .standard,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let nextScope = localScopeAfterReturn
        let recaptured = try await reopened.capturePreparationAuthoritySnapshot(scope: nextScope, consent: nextConsent)
        XCTAssertEqual(recaptured.records.first(where: { $0.id == cloudOnlyID.rawValue })?.episode, cloudOnly)
        XCTAssertEqual(recaptured.records.first(where: { $0.id == original.itemID.rawValue })?.episode?.eligibility, .eligible)
        XCTAssertEqual(recaptured.records.first(where: { $0.id == original.itemID.rawValue })?.episode?.preparedRevisionID,
                       localRevisionID.rawValue)
        XCTAssertEqual(recaptured.records.first(where: { $0.id == held.itemID.rawValue })?.episode?.preparedRevisionID,
                       cloudHeldRevisionID, "an existing row without a current local outcome retains confirmed cloud readiness")
        XCTAssertEqual(recaptured.records.first(where: { $0.id == held.itemID.rawValue })?.episode?.duplicateState, .held)
    }

    func testExpiredManualReceiptsSealPerFeedAndFailClosedOnDamagedReceipt() async throws {
        let root = OwnedTestTemp.root
            .appendingPathComponent("wilted-authority-test-producer-receipts-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite"),
                                          preparationAuthorityEnvironment: environment)
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let urls = ["one", "two", "three"].map { URL(string: "https://feeds.example.org/authority/\($0).xml")! }
        let fixtures = try urls.map { try episodes(feedURL: $0, origin: origin, daysAgo: [1]) }
        for (feed, rows) in fixtures {
            try await store.save(feed: feed)
            try await store.save(subscription: PodcastSubscription(feedID: feed.itemID, subscribedAt: Timestamp(origin)))
            try await store.savePodcastEpisodes(rows, admission: .backfill)
            try await store.addPodcastQueueEpisode(rows[0].itemID, addedAt: Timestamp(origin))
        }
        let first = fixtures[0].episodes[0]
        let second = fixtures[1].episodes[0]
        let third = fixtures[2].episodes[0]
        let expiredAt = origin.addingTimeInterval(10)
        let mixed = try await store.manuallyCompleteEpisodes(
            [first.itemID, second.itemID], at: Timestamp(origin), localNow: origin, undoDuration: 5
        )
        let independent = try await store.manuallyCompleteEpisodes(
            [third.itemID], at: Timestamp(origin.addingTimeInterval(1)),
            localNow: origin.addingTimeInterval(1), undoDuration: 5
        )
        let mixedID = try XCTUnwrap(mixed.operationID)
        let independentID = try XCTUnwrap(independent.operationID)
        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "project-test",
                                                  producerID: "mac-test", feedID: fixtures[0].feed.itemID.rawValue,
                                                  epoch: 0)
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: urls[0], feedID: fixtures[0].feed.itemID,
            episodeIDs: [first.itemID], globalDefaults: .standard, removeAds: true,
            timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let snapshot = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
        let journal = try await store.preparationAuthorityJournalStore(for: fixtures[0].feed.itemID)
        let draining = try PreparationAuthorityJournal(phase: .drainingLocal, scope: scope,
                                                       transferID: "receipt-transfer", snapshot: snapshot)
        try journal.save(draining, expectedGeneration: 0)

        let context = ModelContext(store.container)
        let damaged = LocalLibrarySchemaV19Models.ManualCompletionReceiptRecord(
            operationID: UUID(), createdAt: origin, undoAvailableUntil: expiredAt,
            members: Data("damaged receipt".utf8)
        )
        context.insert(damaged)
        try context.save()
        do {
            _ = try await store.sealExpiredManualCompletions(at: expiredAt)
            XCTFail("a damaged active receipt must stop the seal transaction")
        } catch {}
        context.delete(damaged)
        try context.save()
        var windows = try await store.pendingManualCompletionWindows()
        XCTAssertEqual(Set(windows.keys), [mixedID, independentID], "damaged state must not seal another receipt")

        _ = try await store.sealExpiredManualCompletions(at: expiredAt)
        windows = try await store.pendingManualCompletionWindows()
        XCTAssertEqual(Set(windows.keys), [mixedID], "one held member defers the whole multi-feed receipt")
        let reservations = try await store.manualCompletionCapacityReservations(at: expiredAt)
        XCTAssertEqual(reservations[fixtures[0].feed.itemID], 1)
        XCTAssertEqual(reservations[fixtures[1].feed.itemID], 1)
        XCTAssertNil(reservations[fixtures[2].feed.itemID], "the admitted Local receipt released its reservation")

        let activeScope = try scope.advancingEpoch()
        let activeSnapshot = try snapshot.rebinding(to: activeScope)
        let active = try draining.advancing(to: .activeCloud, scope: activeScope, snapshot: activeSnapshot)
        try journal.save(active, expectedGeneration: draining.generation)
        let returning = try active.advancing(to: .returningLocal)
        try journal.save(returning, expectedGeneration: active.generation)
        let applying = try returning.advancing(to: .applyingLocal, snapshot: activeSnapshot)
        try journal.save(applying, expectedGeneration: returning.generation)
        let localScope = try activeScope.advancingEpoch()
        try journal.removeAfterConfirmedLocal(applying.journalID, confirmedGeneration: applying.generation + 1,
                                              localScope: localScope)
        _ = try await store.sealExpiredManualCompletions(at: expiredAt)
        let windowsAfterReturn = try await store.pendingManualCompletionWindows()
        XCTAssertTrue(windowsAfterReturn.isEmpty)
    }

    func testAuthorityCaptureFailsClosedForMissingOrMismatchedPreparedAudio() async throws {
        let root = OwnedTestTemp.root
            .appendingPathComponent("wilted-authority-test-producer-media-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite"),
                                          preparationAuthorityEnvironment: environment)
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let publicURL = URL(string: "https://feeds.example.org/authority/media.xml")!
        let (feed, rows) = try episodes(feedURL: publicURL, origin: origin, daysAgo: [1])
        let episode = try XCTUnwrap(rows.first)
        try await store.save(feed: feed)
        try await store.save(subscription: PodcastSubscription(feedID: feed.itemID, subscribedAt: Timestamp(origin)))
        try await store.savePodcastEpisodes(rows, admission: .backfill)

        let audioDirectory = root.appendingPathComponent("synthetic-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        let audioURL = audioDirectory.appendingPathComponent("prepared.m4a")
        let bytes = Data("known synthetic prepared bytes".utf8)
        try bytes.write(to: audioURL)
        let hash = try MediaHash.sha256(fileAt: audioURL)
        let revisionID = try RevisionID.derive(podcastDownloadedAudioItemID: episode.itemID, contentHash: hash)
        let revision = try AudioRevision(
            itemID: episode.itemID, revisionID: revisionID, durationSeconds: 60,
            byteCount: Int64(bytes.count), contentHash: hash, mediaType: "audio/mpeg",
            createdAt: Timestamp(origin), schemaVersion: 3
        )
        let transcript = try Transcript(itemID: episode.itemID, revisionID: revisionID,
                                        availability: .available, text: "Synthetic transcript",
                                        updatedAt: Timestamp(origin))
        let outcome = PodcastPreparationOutcome(
            episodeID: episode.itemID, revisionID: revisionID, policyDigest: "synthetic-policy",
            pipelineFingerprint: nil, semanticVersion: PodcastPreparationPipeline.semanticVersion,
            producedAt: Timestamp(origin)
        )
        try await store.saveReadyRevision(revision, mediaURL: audioURL, transcript: transcript, outcome: outcome)
        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "project-test",
                                                  producerID: "mac-test", feedID: feed.itemID.rawValue, epoch: 0)
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: publicURL, feedID: feed.itemID, episodeIDs: [episode.itemID],
            globalDefaults: .standard, removeAds: true, timezone: "UTC",
            offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let valid = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
        XCTAssertEqual(valid.records.first(where: { $0.id == episode.itemID.rawValue })?.episode?.preparedRevisionID,
                       revisionID.rawValue)

        let mismatchedBytes = Data(repeating: 0x58, count: bytes.count)
        XCTAssertEqual(mismatchedBytes.count, bytes.count)
        try mismatchedBytes.write(to: audioURL)
        do {
            _ = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
            XCTFail("a mismatched local media file must not be exported as ready")
        } catch let error as LocalPreparationAuthorityCaptureError {
            XCTAssertEqual(error, .preparedAudioUnavailable(episode.itemID))
        } catch { XCTFail("expected an item-scoped local recovery error, got \(error)") }

        try FileManager.default.removeItem(at: audioURL)
        do {
            _ = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
            XCTFail("a missing local media file must not be exported as ready")
        } catch let error as LocalPreparationAuthorityCaptureError {
            XCTAssertEqual(error, .preparedAudioUnavailable(episode.itemID))
        } catch { XCTFail("expected an item-scoped local recovery error, got \(error)") }
    }

    func testManualCompletionRecoveryDeferralsAndStaleCallbacksRespectFreeze() async throws {
        let root = OwnedTestTemp.root
            .appendingPathComponent("wilted-authority-test-producer-recovery-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryURL = root.appendingPathComponent("library.sqlite")
        let store = try LocalLibraryStore(url: libraryURL, preparationAuthorityEnvironment: environment)
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let publicURL = URL(string: "https://feeds.example.org/authority/recovery.xml")!
        let (feed, episodes) = try episodes(feedURL: publicURL, origin: origin, daysAgo: [1, 2])
        try await store.save(feed: feed)
        try await store.save(subscription: PodcastSubscription(feedID: feed.itemID, subscribedAt: Timestamp(origin)))
        try await store.savePodcastEpisodes(episodes, admission: .backfill)
        try await store.addPodcastQueueEpisode(episodes[1].itemID, addedAt: Timestamp(origin))
        let download = try PodcastDownload(episodeID: episodes[0].itemID, status: .failed,
                                           updatedAt: Timestamp(origin.addingTimeInterval(1)), failureKind: .retryable)
        try await store.save(download: download)
        let completion = try await store.manuallyCompleteEpisodes(
            [episodes[1].itemID], at: Timestamp(origin.addingTimeInterval(2)),
            localNow: origin.addingTimeInterval(2), undoDuration: 10
        )
        let operationID = try XCTUnwrap(completion.operationID)
        let windowsBeforeFreeze = try await store.pendingManualCompletionWindows()
        let undoDeadlineBeforeFreeze = try XCTUnwrap(windowsBeforeFreeze[operationID])
        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "project-test",
                                                  producerID: "mac-test", feedID: feed.itemID.rawValue, epoch: 0)
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: publicURL, feedID: feed.itemID,
            episodeIDs: Set(episodes.map(\.itemID)), globalDefaults: .standard,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let snapshot = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
        let journal = try await store.preparationAuthorityJournalStore(for: feed.itemID)
        try journal.save(PreparationAuthorityJournal(phase: .drainingLocal, scope: scope,
                                                     transferID: "recovery-transfer", snapshot: snapshot),
                         expectedGeneration: 0)

        let recovery = try await store.reconcileWorkTickets(
            now: Timestamp(origin.addingTimeInterval(20)), sequenceFloor: 0,
            importedDeferrals: [WorkTicketImportedDeferral(
                subjectID: episodes[0].itemID.rawValue, policySnapshot: Data("local-policy".utf8),
                processingPolicy: Data("local-processing".utf8), requestSequence: 1
            )]
        )
        XCTAssertEqual(recovery.importedDeferralCount, 0)
        XCTAssertEqual(recovery.adoptedDownloadCount, 0)
        XCTAssertTrue(recovery.errors.contains { $0.message.contains("localWorkFrozen") })
        let tickets = try await store.workTickets()
        XCTAssertFalse(tickets.contains { $0.subjectID == episodes[0].itemID.rawValue })

        let status = try PreparationStatus(stage: .extracting, detail: "stale callback", cancellable: true,
                                           emittedAt: Timestamp(origin.addingTimeInterval(21)))
        let staleEntry = PreparationJournalEntry(id: "stale-entry", itemID: episodes[0].itemID,
                                                  requestID: "stale-request", status: status)
        do { try await store.record(preparation: staleEntry); XCTFail("stale completion crossed the freeze") }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        do {
            _ = try await store.deferRunningWorkTicket(subjectID: episodes[0].itemID.rawValue,
                requestSequence: 1, attemptCount: 1, until: Timestamp(origin.addingTimeInterval(30)),
                reason: .providerUnavailable, at: Timestamp(origin.addingTimeInterval(21)))
            XCTFail("deferred recovery crossed the freeze")
        } catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }

        do { _ = try await store.manuallyCompleteEpisodes([episodes[0].itemID]); XCTFail("manual completion crossed the freeze") }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        do {
            _ = try await store.undoManualCompletion(operationID, at: origin.addingTimeInterval(5))
            XCTFail("Undo crossed the freeze")
        }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        do { _ = try await store.restoreManualCompletion(episodes[1].itemID); XCTFail("Restore crossed the freeze") }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        let sealedFeeds = try await store.sealExpiredManualCompletions(at: origin.addingTimeInterval(30))
        XCTAssertTrue(sealedFeeds.isEmpty, "a held receipt must not release capacity")
        let pendingWindows = try await store.pendingManualCompletionWindows()
        XCTAssertEqual(pendingWindows[operationID], undoDeadlineBeforeFreeze)
        let reservations = try await store.manualCompletionCapacityReservations(at: origin.addingTimeInterval(30))
        XCTAssertEqual(reservations[feed.itemID], 1)
        let recoveryFeeds = try await store.manualCompletionRecoveryFeedIDs()
        XCTAssertEqual(recoveryFeeds, [feed.itemID])
    }
}
