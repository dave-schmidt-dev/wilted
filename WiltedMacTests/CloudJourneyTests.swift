import AppKit
import Foundation
import SwiftUI
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer
@testable import WiltedMac

@MainActor
final class CloudJourneyTests: XCTestCase {
    func testSettingsConsentDownloadsAndReturnsTheExactPreparedRevision() async throws {
        let fixture = try await makeSettingsFixture(self)
        let model = fixture.model
        let authority = fixture.authority

        let baseConsent = try fixture.consent(approvesFixtureLabels: false)
        let baseInjection = try fixture.injection(consent: baseConsent)
        model.cloudPreparationSettingsInjection = baseInjection
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .local)
        XCTAssertTrue(model.canStartCloudPreparationFromSettings)
        let requestsBeforeConsent = await authority.totalRequests()
        XCTAssertEqual(requestsBeforeConsent, 0)
        let catalogsBeforeConsent = await fixture.transport.catalogRequestCount()
        XCTAssertEqual(catalogsBeforeConsent, 0,
                       "Local Settings inspection makes no catalog request.")

        await model.beginCloudPreparationFromSettings(
            consentingTo: baseInjection, confirmedPublicFeed: true,
            confirmedBaselineMetadata: true, confirmedSyntheticFixtureLabels: true
        )
        let requestsAfterUnrequestedLabels = await authority.totalRequests()
        XCTAssertEqual(requestsAfterUnrequestedLabels, 0,
                       "A caller cannot enable labels when the selected consent did not request them.")

        let fixtureConsent = try fixture.consent(approvesFixtureLabels: true)
        let injection = try fixture.injection(consent: fixtureConsent)
        model.cloudPreparationSettingsInjection = injection
        await model.refreshCloudPreparationSettings()

        await model.beginCloudPreparationFromSettings(
            consentingTo: injection, confirmedPublicFeed: false,
            confirmedBaselineMetadata: true, confirmedSyntheticFixtureLabels: true
        )
        await model.beginCloudPreparationFromSettings(
            consentingTo: injection, confirmedPublicFeed: true,
            confirmedBaselineMetadata: false, confirmedSyntheticFixtureLabels: true
        )
        await model.beginCloudPreparationFromSettings(
            consentingTo: injection, confirmedPublicFeed: true,
            confirmedBaselineMetadata: true, confirmedSyntheticFixtureLabels: false
        )
        let requestsAfterMissingConsent = await authority.totalRequests()
        XCTAssertEqual(requestsAfterMissingConsent, 0,
                       "Public-feed, metadata, and requested-label consent all gate activation.")

        let withoutLabels = try recognizedConsent(includesFixtureLabels: false)
        XCTAssertTrue(withoutLabels.contains("No sponsor labels are included"), withoutLabels)
        XCTAssertFalse(withoutLabels.contains("I approve the fixed synthetic sponsor labels"), withoutLabels)
        let withLabels = try recognizedConsent(includesFixtureLabels: true)
        XCTAssertTrue(withLabels.contains("Fixed sponsor labels from the deterministic fixture are included"), withLabels)
        XCTAssertTrue(withLabels.contains("No live labelling service or provider charge"), withLabels)
        XCTAssertTrue(withLabels.contains("I approve the fixed synthetic sponsor labels"), withLabels)

        await model.beginCloudPreparationFromSettings(
            consentingTo: injection, confirmedPublicFeed: true,
            confirmedBaselineMetadata: true, confirmedSyntheticFixtureLabels: true
        )
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .cloudConnected)
        let activeScope = try XCTUnwrap(model.cloudAuthorityScope)
        let beginOptInCount = await authority.count(.beginOptIn)
        let activationCount = await authority.count(.activateOptIn)
        XCTAssertEqual(beginOptInCount, 1)
        XCTAssertEqual(activationCount, 1)

        let savedOptInSnapshot = await authority.firstOptInSnapshot()
        let optInSnapshot = try XCTUnwrap(savedOptInSnapshot)
        let selectedPolicy = try XCTUnwrap(optInSnapshot.records.first(where: { $0.kind == .policy })?.policy)
        XCTAssertTrue(selectedPolicy.removeAds)
        XCTAssertEqual(selectedPolicy.adFree, false)
        XCTAssertEqual(selectedPolicy.removeSelfPromotion, false)
        XCTAssertEqual(selectedPolicy.cloudLabellingApproved, true)
        XCTAssertEqual(selectedPolicy.cloudLabelProvider, "fixture")
        XCTAssertFalse(selectedPolicy.autoKeep)
        XCTAssertFalse(selectedPolicy.autoDownload)
        XCTAssertFalse(selectedPolicy.autoPrepare)

        let entryID = fixture.entry.entryID
        let row = try XCTUnwrap(model.cloudLarderEpisode(entryID.rawValue))
        XCTAssertFalse(row.isReadyMediaAvailable)
        let beforeDownload = await fixture.transport.mediaRangeRequests()
        XCTAssertTrue(beforeDownload.isEmpty, "A fresh catalog exposes metadata without fetching audio.")
        XCTAssertNil(model.podcastDownloadTasks[entryID.rawValue])
        XCTAssertNil(model.podcastPreparationTasks[entryID.rawValue])

        model.downloadEpisode(row)
        let downloaded = await WiltedMacHeadless.eventually("the explicit Mac download is verified") {
            model.cloudCachedMedia[WiltedMacCloudRevisionKey(entryID, fixture.entry.revisionID)] != nil
        }
        XCTAssertTrue(downloaded)
        let activeDelivery = try XCTUnwrap(model.cloudDelivery)
        let cachedValue = try await activeDelivery.cachedMedia(
            entryID: entryID, revisionID: fixture.entry.revisionID
        )
        let cached = try XCTUnwrap(cachedValue)
        XCTAssertEqual(try Data(contentsOf: cached.fileURL), fixture.entry.audio)
        let rangesAfterDownload = await fixture.transport.mediaRangeRequests()
        XCTAssertEqual(rangesAfterDownload, ["bytes=0-\(fixture.entry.audio.count - 1)"])

        let otherRevision = try fixture.entry.replacingAudio(Data(repeating: 0x5a, count: fixture.entry.audio.count))
        let oldPhonePosition = try DevicePlaybackPosition(
            deviceID: "phone-fixture", entryID: entryID, revision: otherRevision.revisionID,
            positionSeconds: 9, isPlaying: false, epoch: activeScope.epoch,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_010)
        )
        let phonePause = try DevicePlaybackPosition(
            deviceID: "phone-fixture", entryID: entryID, revision: fixture.entry.revisionID,
            positionSeconds: 43.25, isPlaying: false, epoch: activeScope.epoch,
            publishedAt: Date(timeIntervalSince1970: 1_700_000_020)
        )
        do {
            _ = try await activeDelivery.storePlaybackProgress(oldPhonePosition)
            XCTFail("Mac progress accepts only the catalog's exact prepared revision.")
        } catch {
            XCTAssertEqual(error as? CloudDeliveryError, .revisionMismatch)
        }
        let savedPause = try await activeDelivery.storePlaybackProgress(phonePause)
        XCTAssertEqual(savedPause.scope, activeScope)
        XCTAssertEqual(savedPause.position, phonePause)

        let playbackBackend = WiltedMacScriptedBackend()
        model.installPlaybackBackendForTesting(playbackBackend)
        let playbackRow = try XCTUnwrap(model.cloudLarderEpisode(entryID.rawValue))
        model.playEpisode(playbackRow)
        await model.waitForPlaybackOperationForTesting()
        XCTAssertEqual(playbackBackend.loadCount, 1)
        XCTAssertEqual(playbackBackend.currentTime, phonePause.positionSeconds, accuracy: 0.001,
                       "Mac playback uses the checkpoint for the exact prepared revision.")

        await model.returnCloudPreparationToLocalFromSettings(for: injection)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .local)
        XCTAssertFalse(model.canStartCloudPreparationFromSettings,
                       "A completed return makes the old consent stale.")
        XCTAssertNil(model.cloudAuthorityScope)
        let store = try XCTUnwrap(model.store)
        let journalStore = try await store.preparationAuthorityJournalStore(for: fixture.feedID)
        XCTAssertNil(try journalStore.load())
        let localScope = try XCTUnwrap(try journalStore.confirmedLocalScope())
        XCTAssertEqual(localScope.epoch, 2)
        XCTAssertEqual(model.cloudHandbackSnapshot?.scope, localScope)
        let handedBackRevision = model.cloudHandbackAuthority?.records
            .first(where: { $0.id == entryID.rawValue })?.episode?.preparedRevisionID
        XCTAssertEqual(handedBackRevision, fixture.entry.revisionID.rawValue)
        let beginReturnCount = await authority.count(.beginReturn)
        let finishReturnCount = await authority.count(.finishReturn)
        let rangesAfterHandback = await fixture.transport.mediaRangeRequests()
        XCTAssertEqual(beginReturnCount, 1)
        XCTAssertEqual(finishReturnCount, 1)
        XCTAssertEqual(rangesAfterHandback.count, 1,
                       "The returned revision is retained without a second download.")
        XCTAssertNil(model.podcastPreparationTasks[entryID.rawValue])
    }

    func testCachedAuthorityWithoutInjectionOffersConnectionRecovery() async throws {
        let entry = try makeWiltedMacCloudEntry(
            feedURL: URL(string: "https://feeds.example.test/cloud-larder.xml")!,
            guid: "settings-recovery", title: "Cached authority recovery"
        )
        let rig = try await makeWiltedMacCloudTestRig(self, entries: [entry])
        rig.model.cloudDeliveryFactory = { scope in
            CloudDelivery(session: rig.session, scope: scope,
                          storageDirectory: rig.root.appendingPathComponent("cloud-cache", isDirectory: true))
        }
        rig.model.cloudPreparationSettingsInjection = nil
        rig.model.cloudAuthorityScope = nil
        await rig.model.refreshCloudPreparationSettings()
        XCTAssertEqual(rig.model.cloudPreparationSettingsSummary.phase, .cloudUnverified)
        XCTAssertTrue(rig.model.canRetryCloudPreparationConnection)

        let rendered = try WiltedMacHeadless.recognizedText(
            WiltedMacCloudSettingsView(model: rig.model, refreshOnAppear: false),
            size: CGSize(width: 760, height: 420)
        ).joined(separator: " ")
        XCTAssertTrue(rendered.contains("Check connection"), rendered)
        XCTAssertFalse(rendered.contains("Verify cloud ownership"), rendered)

        let priorCatalogRequests = await rig.transport.catalogRequestCount()
        await rig.model.retryCloudPreparationFromSettings()
        XCTAssertEqual(rig.model.cloudPreparationSettingsSummary.phase, .cloudConnected)
        XCTAssertEqual(rig.model.cloudAuthorityScope, rig.scope)
        let refreshedCatalogRequests = await rig.transport.catalogRequestCount()
        XCTAssertEqual(refreshedCatalogRequests, priorCatalogRequests + 1)
    }

    func testConfirmedLocalHistoryStaysBoundToItsFeedAndEpoch() async throws {
        let fixture = try await makeSettingsFixture(self)
        let model = fixture.model
        let store = try XCTUnwrap(model.store)
        let feedA = fixture.feedID
        let feedBURL = URL(string: "https://feeds.example.org/cloud-journey/second.xml")!
        let feedB = try ItemID.derivePodcastFeed(from: feedBURL)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_001))
        try await store.save(feed: PodcastFeed(
            itemID: feedB, canonicalURL: feedBURL, title: "Feed B", createdAt: created
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedB, subscribedAt: created))

        let returnedA = try await seedConfirmedLocalScope(store: store, feedID: feedA)
        let ownerAConsent = try settingsJourneyConsent(feedID: feedA, feedURL: fixture.feedURL)
        let freshBConsent = try settingsJourneyConsent(feedID: feedB, feedURL: feedBURL)
        let freshBScope = try PreparationAuthorityScope(
            ownerID: returnedA.ownerID, projectID: returnedA.projectID,
            producerID: returnedA.producerID, feedID: feedB.rawValue, epoch: 0
        )
        let freshB = WiltedMacCloudSettingsInjection(
            feedID: feedB, feedName: "Feed B",
            scope: freshBScope,
            consent: freshBConsent, transport: fixture.authority
        )
        model.cloudPreparationSettingsInjection = freshB
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .local)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.feedName, "Feed B")
        XCTAssertEqual(model.cloudState.preparationSettingsCurrentFeedID, feedB)
        XCTAssertNil(model.cloudState.preparationSettingsCurrentScope)
        XCTAssertTrue(model.canStartCloudPreparationFromSettings,
                      "Feed A's returned epoch must not stale Feed B's first setup.")

        let returnedB = try await seedConfirmedLocalScope(store: store, feedID: feedB)
        let staleAScope = try PreparationAuthorityScope(
            ownerID: returnedA.ownerID, projectID: returnedA.projectID,
            producerID: returnedA.producerID, feedID: feedA.rawValue, epoch: 0
        )
        let staleA = WiltedMacCloudSettingsInjection(
            feedID: feedA, feedName: "Feed A",
            scope: staleAScope,
            consent: ownerAConsent, transport: fixture.authority
        )
        model.cloudPreparationSettingsInjection = staleA
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .local)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.feedName, "Synthetic feed")
        XCTAssertEqual(model.cloudState.preparationSettingsCurrentScope, returnedA)
        XCTAssertFalse(model.canStartCloudPreparationFromSettings,
                       "A stale epoch remains rejected after another feed returns.")

        let currentA = WiltedMacCloudSettingsInjection(
            feedID: feedA, feedName: "Feed A",
            scope: returnedA, consent: ownerAConsent, transport: fixture.authority
        )
        model.cloudPreparationSettingsInjection = currentA
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudState.preparationSettingsCurrentScope, returnedA)
        XCTAssertTrue(model.canStartCloudPreparationFromSettings,
                      "The returned feed's exact current epoch is accepted.")
        XCTAssertEqual(returnedB.epoch, 2)

        model.cloudPreparationSettingsInjection = nil
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .unavailable)
        XCTAssertNil(model.cloudPreparationSettingsSummary.feedName,
                     "Without a selected feed, returned history cannot select an arbitrary subscription.")
        XCTAssertNil(model.cloudState.preparationSettingsCurrentFeedID)
        XCTAssertNil(model.cloudState.preparationSettingsCurrentScope)

        let requestCount = await fixture.authority.totalRequests()
        XCTAssertEqual(requestCount, 0, "Local history checks do not contact the authority client.")
    }

    func testChangedFixtureLabelConsentCannotRetryWhileOptInIsDraining() async throws {
        let fixture = try await makeSettingsFixture(self)
        let model = fixture.model
        let store = try XCTUnwrap(model.store)
        let originalConsent = try fixture.consent(approvesFixtureLabels: false)
        let originalInjection = try fixture.injection(consent: originalConsent)
        let journalStore = try await store.preparationAuthorityJournalStore(for: fixture.feedID)
        let captured = try await store.capturePreparationAuthoritySnapshot(
            scope: originalInjection.scope, consent: originalConsent
        )
        let pending = try PreparationAuthorityJournal(
            generation: 1, phase: .drainingLocal, scope: originalInjection.scope,
            transferID: "settings-draining-fixture", snapshot: captured
        )
        try journalStore.save(pending, expectedGeneration: 0)

        let expandedConsent = try fixture.consent(approvesFixtureLabels: true)
        let replacement = try fixture.injection(consent: expandedConsent)
        model.cloudPreparationSettingsInjection = replacement
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .activationPending)
        XCTAssertTrue(model.canRetryCloudPreparationTransfer)

        await model.retryCloudPreparationFromSettings()
        XCTAssertTrue(model.cloudPreparationSettingsSummary.reason?.contains(
            "different consent"
        ) == true, "Adding synthetic labels requires the consent already saved with the handoff.")
        XCTAssertFalse(model.cloudPreparationSettingsSummary.reason?.localizedCaseInsensitiveContains("retry") == true,
                       "A deterministic consent mismatch does not look like a lost reply.")
        let requestsAfterChangedConsent = await fixture.authority.totalRequests()
        XCTAssertEqual(requestsAfterChangedConsent, 0)
        XCTAssertEqual(try journalStore.load(), pending)
    }

    func testStaleEpochCannotRetryDrainingOptInAndRefreshClearsFailure() async throws {
        let fixture = try await makeSettingsFixture(self)
        let model = fixture.model
        let store = try XCTUnwrap(model.store)
        let originalConsent = try fixture.consent(approvesFixtureLabels: false)
        let originalInjection = try fixture.injection(consent: originalConsent)
        let journalStore = try await store.preparationAuthorityJournalStore(for: fixture.feedID)
        let captured = try await store.capturePreparationAuthoritySnapshot(
            scope: originalInjection.scope, consent: originalConsent
        )
        let pending = try PreparationAuthorityJournal(
            generation: 1, phase: .drainingLocal, scope: originalInjection.scope,
            transferID: "settings-draining-stale-epoch-fixture", snapshot: captured
        )
        try journalStore.save(pending, expectedGeneration: 0)

        let staleEpochScope = try originalInjection.scope.advancingEpoch()
        let staleEpochInjection = WiltedMacCloudSettingsInjection(
            feedID: fixture.feedID, feedName: originalInjection.feedName,
            scope: staleEpochScope, consent: originalConsent, transport: fixture.authority
        )
        model.cloudPreparationSettingsInjection = staleEpochInjection
        await model.refreshCloudPreparationSettings()
        XCTAssertTrue(model.canRetryCloudPreparationTransfer,
                      "The retry guard must still reject a stale epoch even when the feed identity matches.")
        await model.retryCloudPreparationFromSettings()
        XCTAssertTrue(model.cloudPreparationSettingsSummary.reason?.contains(
            "different feed setup"
        ) == true, "A stale epoch has a feed setup recovery, not a lost-reply prompt.")
        XCTAssertFalse(model.cloudPreparationSettingsSummary.reason?.localizedCaseInsensitiveContains("retry") == true)
        let requestsAfterStaleEpoch = await fixture.authority.totalRequests()
        XCTAssertEqual(requestsAfterStaleEpoch, 0)
        XCTAssertEqual(try journalStore.load(), pending,
                       "A stale same-feed epoch leaves the original pending journal intact.")

        model.cloudPreparationSettingsInjection = originalInjection
        await model.refreshCloudPreparationSettings()
        XCTAssertNil(model.cloudPreparationSettingsFailure,
                     "A later independent refresh clears the prior action failure.")
        await model.retryCloudPreparationFromSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .cloudConnected,
                       "The exact saved consent still resumes its legitimate handoff.")
        let requestsAfterMatchingConsent = await fixture.authority.totalRequests()
        XCTAssertEqual(requestsAfterMatchingConsent, 2)
    }
}

@MainActor
private struct MacSettingsJourneyFixture {
    let root: URL
    let feedURL: URL
    let feedID: ItemID
    let entry: WiltedMacCloudMediaFixture
    let model: WiltedMacModel
    let session: CloudSession
    let transport: WiltedMacCloudFixtureTransport
    let authority: MacJourneyAuthorityTransport

    func consent(approvesFixtureLabels: Bool) throws -> PreparationAuthorityFeedConsent {
        try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: feedURL, feedID: feedID, episodeIDs: [],
            globalDefaults: FeedAutomationGlobalDefaults(
                autoKeep: false, autoDownload: false, autoPrepare: false
            ),
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil,
            syntheticFixtureLabelsApproved: approvesFixtureLabels
        )
    }

    func injection(consent: PreparationAuthorityFeedConsent) throws -> WiltedMacCloudSettingsInjection {
        let scope = try PreparationAuthorityScope(
            ownerID: "journey-owner", projectID: "journey-project", producerID: "journey-mac",
            feedID: feedID.rawValue, epoch: 0
        )
        return WiltedMacCloudSettingsInjection(
            feedID: feedID, feedName: "Synthetic episode", scope: scope,
            consent: consent, transport: authority
        )
    }

    func delivery(scope: PreparationAuthorityScope) -> CloudDelivery {
        CloudDelivery(session: session, scope: scope,
                      storageDirectory: root.appendingPathComponent("cloud-cache", isDirectory: true))
    }
}

@MainActor
private func makeSettingsFixture(_ testCase: XCTestCase) async throws -> MacSettingsJourneyFixture {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wilted-authority-test-cloud-journey-\(UUID().uuidString.lowercased())",
                                isDirectory: true)
    let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
    let feedURL = URL(string: "https://feeds.example.org/cloud-journey/feed.xml")!
    let feedID = try ItemID.derivePodcastFeed(from: feedURL)
    let entry = try makeWiltedMacCloudEntry(feedURL: feedURL, guid: "cloud-journey-episode",
                                            title: "Synthetic Cloud Journey", byteCount: 32_768)
    let transport = WiltedMacCloudFixtureTransport(entries: [entry], failIntents: false)
    let session = CloudSession(
        mode: .synthetic, keyStore: WiltedMacCloudFixtureKeyStore(),
        identityTokenStore: WiltedMacCloudFixtureTokenStore(), transport: transport
    )
    let authority = MacJourneyAuthorityTransport(entry: entry)
    let model = WiltedMacModel(
        arguments: [], stateDirectoryOverride: root,
        storeBootstrap: { libraryURL in
            let store = try LocalLibraryStore(url: libraryURL, preparationAuthorityEnvironment: environment)
            let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
            try await store.save(feed: PodcastFeed(
                itemID: feedID, canonicalURL: feedURL, title: "Synthetic feed", createdAt: created
            ))
            try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
            return store
        },
        cloudDeliveryFactory: { scope in
            CloudDelivery(session: session, scope: scope,
                          storageDirectory: root.appendingPathComponent("cloud-cache", isDirectory: true))
        },
        preferences: WiltedMacTestPreferences.ephemeral()
    )
    testCase.addTeardownBlock {
        await model.close()
        try? FileManager.default.removeItem(at: root)
    }
    model.startStoreBootstrap()
    await model.waitForStoreBootstrap()
    XCTAssertEqual(model.startupState, .ready)
    return MacSettingsJourneyFixture(
        root: root, feedURL: feedURL, feedID: feedID, entry: entry, model: model,
        session: session, transport: transport, authority: authority
    )
}

@MainActor
private func recognizedConsent(includesFixtureLabels: Bool) throws -> String {
    let view = CloudPreparationConsentSheet(
        feedName: "Synthetic feed", includesFixtureLabels: includesFixtureLabels,
        confirm: { _, _, _ in }, cancel: {}
    )
    return try WiltedMacHeadless.recognizedText(view, size: CGSize(width: 680, height: 520))
        .joined(separator: " ")
}

private func settingsJourneyConsent(
    feedID: ItemID, feedURL: URL, approvesFixtureLabels: Bool = false
) throws -> PreparationAuthorityFeedConsent {
    try PreparationAuthorityFeedConsent(
        ownerConfirmedPublicFeedURL: feedURL, feedID: feedID, episodeIDs: [],
        globalDefaults: FeedAutomationGlobalDefaults(
            autoKeep: false, autoDownload: false, autoPrepare: false
        ),
        removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil,
        syntheticFixtureLabelsApproved: approvesFixtureLabels
    )
}

private func seedConfirmedLocalScope(
    store: LocalLibraryStore, feedID: ItemID
) async throws -> PreparationAuthorityScope {
    let journalStore = try await store.preparationAuthorityJournalStore(for: feedID)
    let cloudScope = try PreparationAuthorityScope(
        ownerID: "journey-owner", projectID: "journey-project", producerID: "journey-mac",
        feedID: feedID.rawValue, epoch: 1
    )
    let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
    let policy = try PreparationAuthorityPolicy(
        autoKeep: false, autoDownload: false, autoPrepare: false, keptLimit: nil,
        removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
    )
    let snapshot = try PreparationAuthoritySnapshot(scope: cloudScope, records: [.cursor(cursor), .policy(policy)])
    let journal = try PreparationAuthorityJournal(
        generation: 1, phase: .applyingLocal, scope: cloudScope,
        transferID: "settings-returned-fixture", snapshot: snapshot
    )
    try journalStore.save(journal, expectedGeneration: 0)
    let localScope = try cloudScope.advancingEpoch()
    try journalStore.removeAfterConfirmedLocal(
        journal.journalID, confirmedGeneration: 2, localScope: localScope
    )
    return localScope
}

private actor MacJourneyAuthorityTransport: PreparationAuthorityTransport {
    private let entry: WiltedMacCloudMediaFixture
    private var counts: [String: Int] = [:]
    private var transferID: String?
    private var journalID: String?
    private var generation: Int64 = 0
    private var scope: PreparationAuthorityScope?
    private var snapshot: PreparationAuthoritySnapshot?
    private var optInSnapshot: PreparationAuthoritySnapshot?

    init(entry: WiltedMacCloudMediaFixture) { self.entry = entry }

    func count(_ operation: PreparationAuthorityRequest.Operation) -> Int {
        counts[operation.rawValue, default: 0]
    }

    func totalRequests() -> Int { counts.values.reduce(0, +) }
    func firstOptInSnapshot() -> PreparationAuthoritySnapshot? { optInSnapshot }

    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        counts[request.operation.rawValue, default: 0] += 1
        switch request.operation {
        case .beginOptIn:
            guard let incoming = request.snapshot, let journalID = request.journalID,
                  let transferID = request.transferID, let generation = request.journalGeneration else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            self.scope = request.scope
            self.journalID = journalID
            self.transferID = transferID
            self.generation = generation
            self.snapshot = incoming
            self.optInSnapshot = incoming
            return try Self.reply(phase: .frozenToCloud, scope: request.scope, journalID: journalID,
                                  transferID: transferID, generation: generation, snapshot: incoming)

        case .activateOptIn:
            guard let current = snapshot, let journalID, let transferID,
                  let requestGeneration = request.journalGeneration,
                  request.snapshotDigest == current.digest, request.snapshotCount == current.recordCount else {
                throw PreparationAuthorityError.snapshotMismatch
            }
            let activeScope = try request.scope.advancingEpoch()
            let activeSnapshot = try current.rebinding(to: activeScope)
            let activeGeneration = requestGeneration + 1
            self.scope = activeScope
            self.generation = activeGeneration
            self.snapshot = activeSnapshot
            return try Self.reply(phase: .activeCloud, scope: activeScope, journalID: journalID,
                                  transferID: transferID, generation: activeGeneration, snapshot: activeSnapshot)

        case .beginReturn:
            guard let current = snapshot, let journalID, let transferID,
                  let generation = request.journalGeneration, request.scope == scope else {
                throw PreparationAuthorityError.staleEpoch
            }
            let prepared = try makePreparedHandbackSnapshot(from: current, entry: entry)
            let state = try PreparationAuthorityState(
                scope: request.scope, phase: .frozenToLocal, transferID: transferID,
                journalID: journalID, journalGeneration: generation,
                snapshotDigest: prepared.digest, snapshotCount: prepared.recordCount
            )
            snapshot = prepared
            self.generation = generation
            return try PreparationAuthorityReply(accepted: true, state: state, snapshot: prepared)

        case .finishReturn:
            guard let journalID, let transferID, request.journalID == journalID,
                  request.transferID == transferID, let generation = request.journalGeneration,
                  request.scope == scope else { throw PreparationAuthorityError.staleEpoch }
            let localScope = try request.scope.advancingEpoch()
            self.scope = localScope
            self.generation = generation + 1
            let state = try PreparationAuthorityState(
                scope: localScope, phase: .local, journalID: journalID,
                journalGeneration: self.generation
            )
            return try PreparationAuthorityReply(accepted: true, state: state)

        case .status, .claim, .publish, .abandonClaim:
            throw PreparationAuthorityError.serverRejected("unsupported_journey_operation")
        }
    }

    private static func reply(
        phase: PreparationAuthorityPhase, scope: PreparationAuthorityScope,
        journalID: String, transferID: String, generation: Int64,
        snapshot: PreparationAuthoritySnapshot
    ) throws -> PreparationAuthorityReply {
        let state = try PreparationAuthorityState(
            scope: scope, phase: phase, transferID: transferID, journalID: journalID,
            journalGeneration: generation, snapshotDigest: snapshot.digest,
            snapshotCount: snapshot.recordCount
        )
        return try PreparationAuthorityReply(accepted: true, state: state)
    }
}

private func makePreparedHandbackSnapshot(
    from snapshot: PreparationAuthoritySnapshot, entry: WiltedMacCloudMediaFixture
) throws -> PreparationAuthoritySnapshot {
    let metadata = try PreparationAuthorityEpisode(
        episodeID: entry.entryID.rawValue,
        fingerprint: MediaHash.sha256(text: PodcastEpisodeIdentityMatcher.normalizedTitle(entry.title)),
        publishedAtMilliseconds: 1_700_000_000_000 + entry.order,
        durationMilliseconds: 120_000, byteCount: Int64(entry.audio.count),
        eligibility: .eligible, decision: .keep, duplicateState: .none, duplicateMembers: [],
        preparedRevisionID: entry.revisionID.rawValue
    )
    return try PreparationAuthoritySnapshot(
        scope: snapshot.scope, records: snapshot.records + [.episode(metadata)]
    )
}
