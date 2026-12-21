import AppKit
import SwiftUI
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacCloudSettingsTests: XCTestCase {
    func testLocalDefaultRendersBriefUnavailableStatusInBothAppearances() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        addTeardownBlock { await model.close() }
        XCTAssertNil(model.cloudDelivery)
        XCTAssertNil(model.cloudDeliveryFactory)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .checking)
        XCTAssertFalse(model.cloudPreparationSettingsSummary.statusLine.localizedCaseInsensitiveContains("locally"))
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .unavailable)

        for scheme in [ColorScheme.light, .dark] {
            let rendered = try renderedSettingsCard(model, scheme: scheme)
            XCTAssertTrue(rendered.contains("Your Mac prepares episodes locally."), rendered)
            XCTAssertEqual(WiltedMacCloudSettingsView.cardTitle, "Per-feed Cloud handoff")
            XCTAssertTrue(rendered.contains("Per-feed Cloud handoff"), rendered)
            XCTAssertTrue(rendered.contains("Moves one feed"), rendered)
            XCTAssertTrue(rendered.contains("Preparing → Transcription"), rendered)
            XCTAssertFalse(rendered.contains("https://"), rendered)
        }
    }

    func testWithdrawnOrStaleFeedConsentNeverCallsTheInjectedTransport() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        addTeardownBlock { await model.close() }
        let transport = SettingsCountingAuthorityTransport()
        let first = try injection(feed: "https://feeds.example.org/one.xml", transport: transport)
        model.cloudPreparationSettingsInjection = first

        await model.beginCloudPreparationFromSettings(
            consentingTo: first, confirmedPublicFeed: true, confirmedBaselineMetadata: false
        )
        await model.beginCloudPreparationFromSettings(
            consentingTo: first, confirmedPublicFeed: false, confirmedBaselineMetadata: true
        )
        let replacement = try injection(feed: "https://feeds.example.org/two.xml", transport: transport)
        model.cloudPreparationSettingsInjection = replacement
        await model.beginCloudPreparationFromSettings(
            consentingTo: first, confirmedPublicFeed: true, confirmedBaselineMetadata: true
        )

        let requestCount = await transport.requestCount()
        XCTAssertEqual(requestCount, 0)
        XCTAssertTrue(model.cloudPreparationSettingsFailure?.contains("selected feed changed") == true)
    }

    func testSameFeedWithWrongOwnerCannotRetryPendingHandoff() async throws {
        let (model, root, _) = try await makeModel(phase: .returningLocal)
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        let transport = SettingsCountingAuthorityTransport()
        let wrongOwner = try injection(
            feed: "https://feeds.example.org/settings/feed.xml", transport: transport, ownerID: "other-owner"
        )
        model.cloudPreparationSettingsInjection = wrongOwner
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .returnPending)
        XCTAssertFalse(model.canRetryCloudPreparationTransfer)

        await model.retryCloudPreparationFromSettings()

        let requestCount = await transport.requestCount()
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .returnPending)
        XCTAssertFalse(model.cloudPreparationSettingsIsChecking)
    }

    func testDurablePendingReturnStaysFrozenAndNeverFallsBackToLocal() async throws {
        let (model, root, _) = try await makeModel(phase: .returningLocal)
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .returnPending)
        XCTAssertFalse(model.cloudPreparationSettingsSummary.statusLine.localizedCaseInsensitiveContains("locally"))
        XCTAssertTrue(model.cloudPreparationSettingsSummary.reason?.contains("Restore the cloud connection that started it") == true)
        XCTAssertFalse(model.canRetryCloudPreparationTransfer)
    }

    func testMacSettingsRenderPendingAndReturnProgressTruthfully() async throws {
        let (model, root, _) = try await makeModel(phase: .applyingLocal)
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .applyingLocal)
        let text = try WiltedMacHeadless.recognizedText(
            WiltedMacCloudSettingsView(model: model, refreshOnAppear: false),
            size: CGSize(width: 700, height: 420)
        ).joined(separator: " ")
        XCTAssertTrue(text.contains("applying the returned preparation data"), text)
        XCTAssertFalse(text.contains("Your Mac prepares episodes locally."), text)
    }

    func testLostActivationReplyRetriesThenCompletesSettingsHandoff() async throws {
        let (model, root, feedID) = try await makeModel(phase: nil)
        addTeardownBlock {
            await model.close()
            try? FileManager.default.removeItem(at: root)
        }
        let transport = SettingsLostActivationReplyTransport()
        let selected = try injection(
            feed: "https://feeds.example.org/settings/feed.xml", transport: transport
        )
        XCTAssertEqual(selected.feedID, feedID)
        model.cloudPreparationSettingsInjection = selected
        await model.refreshCloudPreparationSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .local)

        await model.beginCloudPreparationFromSettings(
            consentingTo: selected, confirmedPublicFeed: true, confirmedBaselineMetadata: true
        )
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .activationPending)
        XCTAssertTrue(model.cloudPreparationSettingsSummary.reason?.contains("Retry") == true)
        XCTAssertFalse(model.cloudPreparationSettingsIsChecking)
        let firstActivationCount = await transport.count(.activateOptIn)
        XCTAssertEqual(firstActivationCount, 1)

        await model.retryCloudPreparationFromSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .cloudUnverified)
        XCTAssertFalse(model.cloudPreparationSettingsIsChecking)
        let store = try XCTUnwrap(model.store)
        let journalStore = try await store.preparationAuthorityJournalStore(for: feedID)
        XCTAssertEqual(try journalStore.load()?.phase, .activeCloud)
        let activationCountAfterRetry = await transport.count(.activateOptIn)
        XCTAssertEqual(activationCountAfterRetry, 1, "retry must use the accepted activation")

        await model.verifyCloudPreparationAuthorityFromSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .cloudConnected)
        await model.returnCloudPreparationToLocalFromSettings(for: selected)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .applyingLocal)
        XCTAssertFalse(model.cloudPreparationSettingsSummary.statusLine.localizedCaseInsensitiveContains("locally"))
        XCTAssertTrue(model.cloudPreparationSettingsSummary.reason?.contains("Retry") == true)
        XCTAssertFalse(model.cloudPreparationSettingsIsChecking)
        XCTAssertEqual(try journalStore.load()?.phase, .applyingLocal)
        let firstFinishReturnCount = await transport.count(.finishReturn)
        XCTAssertEqual(firstFinishReturnCount, 1)

        await model.retryCloudPreparationFromSettings()
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .local)
        XCTAssertFalse(model.cloudPreparationSettingsIsChecking)
        XCTAssertNil(try journalStore.load(), "Local is shown only after the return is acknowledged")
        XCTAssertEqual(try journalStore.confirmedLocalScope()?.epoch, 2)
        let beginReturnCount = await transport.count(.beginReturn)
        let finishReturnCount = await transport.count(.finishReturn)
        XCTAssertEqual(beginReturnCount, 1)
        XCTAssertEqual(finishReturnCount, 2, "retry must recover the server's accepted return")
        XCTAssertFalse(model.canStartCloudPreparationFromSettings)
        let beginOptInCountBeforeStaleConsent = await transport.count(.beginOptIn)
        await model.beginCloudPreparationFromSettings(
            consentingTo: selected, confirmedPublicFeed: true, confirmedBaselineMetadata: true
        )
        let beginOptInCountAfterStaleConsent = await transport.count(.beginOptIn)
        XCTAssertEqual(beginOptInCountAfterStaleConsent, beginOptInCountBeforeStaleConsent)
        XCTAssertEqual(model.cloudPreparationSettingsSummary.phase, .local)
        XCTAssertTrue(model.cloudPreparationSettingsSummary.reason?.contains("out of date") == true)
    }

    private func injection(
        feed rawURL: String, transport: any PreparationAuthorityTransport,
        ownerID: String = "settings-owner"
    ) throws -> WiltedMacCloudSettingsInjection {
        let url = try XCTUnwrap(URL(string: rawURL))
        let feedID = try ItemID.derivePodcastFeed(from: url)
        let scope = try PreparationAuthorityScope(
            ownerID: ownerID, projectID: "settings-project", producerID: "settings-mac",
            feedID: feedID.rawValue, epoch: 0
        )
        let consent = try PreparationAuthorityFeedConsent(
            ownerConfirmedPublicFeedURL: url, feedID: feedID, episodeIDs: [],
            globalDefaults: .standard, removeAds: true, timezone: "UTC",
            offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        return WiltedMacCloudSettingsInjection(
            feedID: feedID, feedName: url.lastPathComponent, scope: scope,
            consent: consent, transport: transport
        )
    }

    private func makeModel(
        phase: PreparationAuthorityJournalPhase?
    ) async throws -> (WiltedMacModel, URL, ItemID) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-authority-test-settings-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        let feedURL = URL(string: "https://feeds.example.org/settings/feed.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let epoch = phase == .activeCloud || phase == .returningLocal || phase == .applyingLocal ? 1 : 0
        let scope = try PreparationAuthorityScope(
            ownerID: "settings-owner", projectID: "settings-project", producerID: "settings-mac",
            feedID: feedID.rawValue, epoch: epoch
        )
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: root,
            storeBootstrap: { libraryURL in
                let store = try LocalLibraryStore(url: libraryURL, preparationAuthorityEnvironment: environment)
                let now = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Settings fixture", createdAt: now
                ))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: now))
                if let phase {
                    let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
                    let policy = try PreparationAuthorityPolicy(
                        autoKeep: false, autoDownload: false, autoPrepare: false, keptLimit: nil,
                        removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
                    )
                    let snapshot = try PreparationAuthoritySnapshot(scope: scope, records: [.cursor(cursor), .policy(policy)])
                    let journal = try PreparationAuthorityJournal(
                        generation: 1, phase: phase, scope: scope,
                        transferID: "settings-fixture-transfer", snapshot: snapshot
                    )
                    let journalStore = try await store.preparationAuthorityJournalStore(for: feedID)
                    try journalStore.save(journal, expectedGeneration: 0)
                }
                return store
            },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        XCTAssertEqual(model.startupState, .ready)
        return (model, root, feedID)
    }

    private func renderedSettingsCard(_ model: WiltedMacModel, scheme: ColorScheme) throws -> String {
        let size = CGSize(width: 760, height: 420)
        let appearance: NSAppearance.Name = scheme == .dark ? .darkAqua : .aqua
        let content = WiltedMacCloudSettingsView(model: model, refreshOnAppear: false)
            .padding(WiltedTheme.Spacing.medium)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(WiltedTheme.color(.page, scheme: scheme))
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: AnyView(content))
        host.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        return try WiltedMacHeadless.recognizedText(in: host).joined(separator: " ")
    }
}

private actor SettingsCountingAuthorityTransport: PreparationAuthorityTransport {
    private var requests = 0
    func requestCount() -> Int { requests }
    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        requests += 1
        throw URLError(.notConnectedToInternet)
    }
}

private actor SettingsLostActivationReplyTransport: PreparationAuthorityTransport {
    private var requestCounts: [String: Int] = [:]
    private var frozenReply: PreparationAuthorityReply?
    private var activeReply: PreparationAuthorityReply?
    private var localReply: PreparationAuthorityReply?
    private var activeSnapshot: PreparationAuthoritySnapshot?
    private var journalID: String?
    private var transferID: String?

    func count(_ operation: PreparationAuthorityRequest.Operation) -> Int {
        requestCounts[operation.rawValue, default: 0]
    }

    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        requestCounts[request.operation.rawValue, default: 0] += 1
        switch request.operation {
        case .beginOptIn:
            if let activeReply { return activeReply }
            if let frozenReply { return frozenReply }
            guard let snapshot = request.snapshot, let journalID = request.journalID,
                  let transferID = request.transferID, let generation = request.journalGeneration else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            self.journalID = journalID
            self.transferID = transferID
            self.activeSnapshot = snapshot
            let state = try PreparationAuthorityState(
                scope: request.scope, phase: .frozenToCloud, transferID: transferID,
                journalID: journalID, journalGeneration: generation,
                snapshotDigest: snapshot.digest, snapshotCount: snapshot.recordCount
            )
            let reply = try PreparationAuthorityReply(accepted: true, state: state)
            frozenReply = reply
            return reply

        case .activateOptIn:
            if let activeReply { return activeReply }
            guard let snapshot = activeSnapshot, let journalID, let transferID,
                  let generation = request.journalGeneration else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            let activeScope = try request.scope.advancingEpoch()
            let rebound = try snapshot.rebinding(to: activeScope)
            let state = try PreparationAuthorityState(
                scope: activeScope, phase: .activeCloud, transferID: transferID,
                journalID: journalID, journalGeneration: generation + 1,
                snapshotDigest: rebound.digest, snapshotCount: rebound.recordCount
            )
            let reply = try PreparationAuthorityReply(accepted: true, state: state)
            activeSnapshot = rebound
            activeReply = reply
            throw URLError(.timedOut)

        case .status:
            guard let activeReply, request.scope == activeReply.state.scope else {
                throw PreparationAuthorityError.staleEpoch
            }
            return activeReply

        case .beginReturn:
            guard let activeReply, let snapshot = activeSnapshot, let journalID, let transferID,
                  let generation = request.journalGeneration,
                  request.scope == activeReply.state.scope,
                  request.journalID == journalID, request.transferID == transferID else {
                throw PreparationAuthorityError.staleEpoch
            }
            let state = try PreparationAuthorityState(
                scope: request.scope, phase: .frozenToLocal, transferID: transferID,
                journalID: journalID, journalGeneration: generation,
                snapshotDigest: snapshot.digest, snapshotCount: snapshot.recordCount
            )
            return try PreparationAuthorityReply(accepted: true, state: state, snapshot: snapshot)

        case .finishReturn:
            if let localReply { return localReply }
            guard let journalID, let generation = request.journalGeneration,
                  request.journalID == journalID, let snapshot = request.snapshot else {
                throw PreparationAuthorityError.staleJournal
            }
            let localScope = try request.scope.advancingEpoch()
            let state = try PreparationAuthorityState(
                scope: localScope, phase: .local, journalID: journalID, journalGeneration: generation + 1
            )
            let reply = try PreparationAuthorityReply(accepted: true, state: state)
            localReply = reply
            activeSnapshot = snapshot
            throw URLError(.timedOut)

        case .claim, .publish, .abandonClaim:
            throw PreparationAuthorityError.serverRejected("unsupported_test_operation")
        }
    }
}
