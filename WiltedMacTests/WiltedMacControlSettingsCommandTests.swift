import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

/// The show and app settings commands: what they read, what they refuse, and that every success is
/// a value read back fresh from the store or preferences. No network, Keychain or timing waits.
@MainActor
final class WiltedMacControlSettingsCommandTests: XCTestCase {
    private static let podcastURL = URL(string: "https://feeds.example.test/settings-show.xml")!
    private static let articleURL = URL(string: "https://feeds.example.test/settings-news.xml")!
    static let showKeys = [
        "auto-keep", "auto-download", "auto-prepare", "kept-limit", "ad-free", "remove-self-promotion",
        "loudness", "ad-finding", "start-offset", "speed",
    ]
    static let appKeys = [
        "transcription", "processing", "off-peak-window", "refresh", "download", "remove-ads", "level-voices",
        "auto-keep", "prepare-downloaded", "download-larder", "kept-limit", "cloud-window-limit",
        "cloud-30-day-limit",
    ]

    struct Rig {
        let model: WiltedMacModel
        let commands: WiltedMacControlCommands
        let podcastID: String
        let articleID: String
    }

    // MARK: Availability and wire format

    func testSettingsCommandsAreUnavailableBeforeTheLibraryLoads() async throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("ctl-settings-unavailable"),
            podcastFeedClient: PodcastFeedClient(loader: FixedBodyLoader(body: Data())),
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        let commands = WiltedMacControlCommands(model: model)
        let requests: [WiltedMacControlRequest] = [
            .show(feed: "item-missing"),
            .showSet(feed: "item-missing", key: "auto-keep", value: "on", confirm: true),
            .settings,
            .set(key: "remove-ads", value: "off", confirm: true),
        ]
        for request in requests {
            let response = await commands.execute(request)
            XCTAssertEqual(response.code, .unavailable, request.command.rawValue)
            XCTAssertNil(response.settings)
        }
    }

    func testDecodingAllowsOnlyTheDocumentedFieldsForEachSettingsCommand() throws {
        let valid: [(String, WiltedMacControlRequest)] = [
            (#"{"v":1,"command":"show","feed":"f1"}"#, .show(feed: "f1")),
            (
                #"{"v":1,"command":"show-set","feed":"f1","key":"speed","value":"1.5"}"#,
                .showSet(feed: "f1", key: "speed", value: "1.5", confirm: false)
            ),
            (
                #"{"v":1,"command":"show-set","feed":"f1","key":"ad-finding","value":"on","confirm":true}"#,
                .showSet(feed: "f1", key: "ad-finding", value: "on", confirm: true)
            ),
            (#"{"v":1,"command":"settings"}"#, .settings),
            (#"{"v":1,"command":"set","key":"refresh","value":"12"}"#, .set(key: "refresh", value: "12", confirm: false)),
            (
                #"{"v":1,"command":"set","key":"transcription","value":"cloud","confirm":true}"#,
                .set(key: "transcription", value: "cloud", confirm: true)
            ),
        ]
        for (json, expected) in valid {
            XCTAssertEqual(try WiltedMacControlProtocol.decodeRequest(Data(json.utf8)), expected, json)
        }
        let invalid = [
            #"{"v":1,"command":"show"}"#, #"{"v":1,"command":"show","feed":"  "}"#,
            #"{"v":1,"command":"show","feed":"f1","key":"speed"}"#,
            #"{"v":1,"command":"show-set","feed":"f1","key":"speed"}"#,
            #"{"v":1,"command":"show-set","feed":"f1","value":"1"}"#,
            #"{"v":1,"command":"show-set","key":"speed","value":"1"}"#,
            #"{"v":1,"command":"show-set","feed":"f1","key":"speed","value":1.5}"#,
            #"{"v":1,"command":"show-set","feed":"f1","key":"speed","value":"1","confirm":"yes"}"#,
            #"{"v":1,"command":"show-set","feed":"f1","key":"speed","value":"1","extra":true}"#,
            #"{"v":1,"command":"settings","key":"refresh"}"#, #"{"v":1,"command":"settings","confirm":true}"#,
            #"{"v":1,"command":"set","key":"refresh"}"#, #"{"v":1,"command":"set","value":"12"}"#,
            #"{"v":1,"command":"set","feed":"f1","key":"refresh","value":"12"}"#,
            #"{"v":1,"command":"set","key":"refresh","value":null}"#,
        ]
        for json in invalid {
            XCTAssertThrowsError(try WiltedMacControlProtocol.decodeRequest(Data(json.utf8)), json) {
                XCTAssertTrue($0 is WiltedMacControlDecodeError, json)
            }
        }
    }

    func testSettingsRowsAreAbsentFromOtherResponsesAndCustomisedIsAbsentFromAppRows() throws {
        func object(_ response: WiltedMacControlResponse) throws -> [String: Any] {
            let line = WiltedMacControlProtocol.encodeResponseLine(response)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.dropLast())) as? [String: Any])
        }
        XCTAssertNil(try object(.ok("Done.", feeds: []))["settings"])
        XCTAssertNil(try object(.error(.failed, "No."))["settings"])
        let rows = [
            WiltedMacControlSettingRow(key: "refresh", value: "12", customised: nil),
            WiltedMacControlSettingRow(key: "auto-keep", value: "on", customised: true),
        ]
        let encoded = try XCTUnwrap(try object(.ok("2.", settings: rows))["settings"] as? [[String: Any]])
        XCTAssertNil(encoded[0]["customised"])
        XCTAssertEqual(encoded[1]["customised"] as? Bool, true)
    }

    // MARK: Show settings

    func testShowListsEverySettingForAPodcastAndOnlyThePolicyOnesForAnArticleFeed() async throws {
        let rig = try await makeRig("ctl-show-rows")
        let podcast = try await showRows(rig, rig.podcastID)
        XCTAssertEqual(podcast.map(\.key), Self.showKeys)
        XCTAssertEqual(podcast.map(\.customised), Array(repeating: false, count: Self.showKeys.count))
        XCTAssertEqual(
            podcast.map(\.value),
            ["default", "default", "default", "default", "off", "off", "default", "off", "0", "default"])
        let article = try await showRows(rig, rig.articleID)
        XCTAssertEqual(article.map(\.key), ["auto-keep", "auto-prepare", "kept-limit"])
        let byURL = await rig.commands.execute(.show(feed: Self.podcastURL.absoluteString))
        XCTAssertEqual(byURL.settings, podcast)
        let missing = await rig.commands.execute(.show(feed: "item-missing"))
        XCTAssertEqual(missing.code, .notFound)
    }

    func testEveryShowKeyIsSetReadBackAndRestored() async throws {
        let rig = try await makeRig("ctl-show-every-key")
        let initial = try await showRows(rig, rig.podcastID)
        let steps: [(key: String, value: String, restore: String)] = [
            ("auto-keep", "on", "default"), ("auto-download", "off", "default"), ("auto-prepare", "on", "default"),
            ("kept-limit", "3", "default"), ("ad-free", "on", "off"), ("remove-self-promotion", "on", "off"),
            ("loudness", "off", "default"), ("ad-finding", "on", "off"), ("start-offset", "30", "0"),
            ("speed", "1.25", "default"),
        ]
        XCTAssertEqual(steps.map(\.key), Self.showKeys)
        for step in steps {
            let changed = await rig.commands.execute(
                .showSet(feed: rig.podcastID, key: step.key, value: step.value, confirm: true))
            XCTAssertTrue(changed.ok, "\(step.key): \(changed.message)")
            let rows = try await showRows(rig, rig.podcastID)
            for (row, before) in zip(rows, initial) {
                if row.key == step.key {
                    XCTAssertEqual(row.value, step.value, step.key)
                    XCTAssertTrue(row.customised == true, step.key)
                } else {
                    XCTAssertEqual(row, before, "\(step.key) changed \(row.key)")
                }
            }
            let restored = await rig.commands.execute(
                .showSet(feed: rig.podcastID, key: step.key, value: step.restore, confirm: false))
            XCTAssertTrue(restored.ok, "\(step.key): \(restored.message)")
            let after = try await showRows(rig, rig.podcastID)
            XCTAssertEqual(after, initial, "restoring \(step.key)")
        }
    }

    func testShowValuesLandWhereTheScreensReadThem() async throws {
        let rig = try await makeRig("ctl-show-landing")
        let id = rig.podcastID
        for (key, value) in [
            ("auto-keep", "on"), ("kept-limit", "4"), ("ad-free", "on"), ("remove-self-promotion", "on"),
            ("loudness", "off"), ("ad-finding", "on"), ("start-offset", "45"), ("speed", "1.5"),
        ] {
            let response = await rig.commands.execute(.showSet(feed: id, key: key, value: value, confirm: true))
            XCTAssertTrue(response.ok, "\(key): \(response.message)")
        }
        let store = try XCTUnwrap(rig.model.store)
        let policy = try await store.feedAutomationPolicy(for: ItemID(rawValue: id))
        XCTAssertEqual(policy.autoKeep, .on)
        XCTAssertEqual(policy.keptLimit, .explicit(4))
        let preferences = rig.model.preferences
        XCTAssertEqual(WiltedMacAdFreeFeedPreference(preferences: preferences).feedIDs, [id])
        XCTAssertEqual(WiltedMacSelfPromotionPreference(preferences: preferences).feedIDs, [id])
        XCTAssertEqual(WiltedMacLoudnessPreference(preferences: preferences).offFeedIDs, [id])
        XCTAssertEqual(AdLabellerPreferences(preferences: preferences).confirmedFeedIDs, [id])
        let board = WiltedMacFeedPolicyBoard(model: rig.model)
        await board.reload()
        XCTAssertEqual(board.startOffsetSeconds(for: id), 45)
        XCTAssertEqual(board.showPlaybackSpeed(for: id), 1.5)
    }

    func testArticleFeedsRefuseSettingsThatDoNotApplyAndKeepTheOnesThatDo() async throws {
        let rig = try await makeRig("ctl-show-article")
        let before = try await showRows(rig, rig.articleID)
        for (key, value) in [
            ("auto-download", "on"), ("ad-free", "on"), ("remove-self-promotion", "on"), ("loudness", "on"),
            ("ad-finding", "on"), ("start-offset", "30"), ("speed", "1.5"),
        ] {
            let response = await rig.commands.execute(
                .showSet(feed: rig.articleID, key: key, value: value, confirm: true))
            XCTAssertEqual(response.code, .badRequest, key)
            XCTAssertTrue(response.message.contains("article feed"), response.message)
        }
        let preferences = rig.model.preferences
        XCTAssertEqual(WiltedMacAdFreeFeedPreference(preferences: preferences).feedIDs, [])
        XCTAssertEqual(WiltedMacSelfPromotionPreference(preferences: preferences).feedIDs, [])
        XCTAssertEqual(AdLabellerPreferences(preferences: preferences).confirmedFeedIDs, [])
        let unchanged = try await showRows(rig, rig.articleID)
        XCTAssertEqual(unchanged, before)

        for (key, value, restore) in [("auto-keep", "on", "default"), ("kept-limit", "2", "default")] {
            let set = await rig.commands.execute(.showSet(feed: rig.articleID, key: key, value: value, confirm: false))
            XCTAssertTrue(set.ok, set.message)
            let rows = try await showRows(rig, rig.articleID)
            XCTAssertEqual(rows.first { $0.key == key }?.value, value)
            _ = await rig.commands.execute(.showSet(feed: rig.articleID, key: key, value: restore, confirm: false))
        }
        let restored = try await showRows(rig, rig.articleID)
        XCTAssertEqual(restored, before)
    }

    func testBadShowValuesAndKeysChangeNothing() async throws {
        let rig = try await makeRig("ctl-show-bad")
        let before = try await showRows(rig, rig.podcastID)
        let bad: [(String, String)] = [
            ("auto-keep", "maybe"), ("auto-download", ""), ("auto-prepare", "1"),
            ("kept-limit", "0"), ("kept-limit", "-1"), ("kept-limit", "2.5"), ("kept-limit", "many"),
            ("kept-limit", "unlimited"), ("ad-free", "default"), ("remove-self-promotion", "default"),
            ("loudness", "maybe"), ("ad-finding", "default"), ("ad-finding", "yes"),
            ("start-offset", "-1"), ("start-offset", "soon"), ("start-offset", "nan"), ("start-offset", "inf"),
            ("start-offset", "99999999"), ("speed", "3"), ("speed", "1.1"), ("speed", "0"), ("speed", "fast"),
            ("transcription", "cloud"), ("colour", "on"),
        ]
        for (key, value) in bad {
            let response = await rig.commands.execute(
                .showSet(feed: rig.podcastID, key: key, value: value, confirm: true))
            XCTAssertEqual(response.code, .badRequest, "\(key) \(value)")
        }
        let missing = await rig.commands.execute(.showSet(feed: "item-missing", key: "speed", value: "1", confirm: true))
        XCTAssertEqual(missing.code, .notFound)
        let after = try await showRows(rig, rig.podcastID)
        XCTAssertEqual(after, before)
        XCTAssertEqual(AdLabellerPreferences(preferences: rig.model.preferences).confirmedFeedIDs, [])
    }

    func testSendingAShowToTheOnlineAdFinderNeedsConfirm() async throws {
        let rig = try await makeRig("ctl-show-confirm")
        let refused = await rig.commands.execute(
            .showSet(feed: rig.podcastID, key: "ad-finding", value: "on", confirm: false))
        XCTAssertEqual(refused.code, .needsConfirm)
        XCTAssertEqual(AdLabellerPreferences(preferences: rig.model.preferences).confirmedFeedIDs, [])
        let still = try await showRows(rig, rig.podcastID)
        XCTAssertEqual(still.first { $0.key == "ad-finding" }?.value, "off")

        let applied = await rig.commands.execute(
            .showSet(feed: rig.podcastID, key: "ad-finding", value: "on", confirm: true))
        XCTAssertTrue(applied.ok, applied.message)
        XCTAssertEqual(AdLabellerPreferences(preferences: rig.model.preferences).confirmedFeedIDs, [rig.podcastID])
        let off = await rig.commands.execute(
            .showSet(feed: rig.podcastID, key: "ad-finding", value: "off", confirm: false))
        XCTAssertTrue(off.ok, "turning it off never needs confirm: \(off.message)")
        XCTAssertEqual(AdLabellerPreferences(preferences: rig.model.preferences).confirmedFeedIDs, [])
    }

    func testAFailedShowSaveIsNotReportedAsSuccess() async throws {
        let rig = try await makeRig("ctl-show-failed-save")
        rig.commands.configureBoardForTesting = { board in
            board.beforeFeedPolicySaveHookForTesting = { _ in throw SettingsTestFailure.boom }
        }
        let response = await rig.commands.execute(
            .showSet(feed: rig.podcastID, key: "auto-keep", value: "on", confirm: true))
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.code, .failed)
        let store = try XCTUnwrap(rig.model.store)
        let saved = try await store.feedAutomationPolicy(for: ItemID(rawValue: rig.podcastID))
        XCTAssertEqual(saved.autoKeep, .useGlobal)
        rig.commands.configureBoardForTesting = nil
        let rows = try await showRows(rig, rig.podcastID)
        XCTAssertEqual(rows.first { $0.key == "auto-keep" }?.value, "default")
    }

    // MARK: Boards on screen

    func testABoardLoadedBeforeAControlChangeShowsTheNewValueAndDoesNotWriteTheOldOneBack() async throws {
        let rig = try await makeRig("ctl-show-boards")
        let id = rig.podcastID
        let board = WiltedMacFeedPolicyBoard(model: rig.model)
        await board.reload()
        XCTAssertEqual(board.policy(for: id).autoKeep, .useGlobal)
        for (key, value) in [("auto-keep", "on"), ("start-offset", "30"), ("remove-self-promotion", "on"), ("speed", "1.5")] {
            let response = await rig.commands.execute(.showSet(feed: id, key: key, value: value, confirm: true))
            XCTAssertTrue(response.ok, response.message)
            await board.controlReloadTask?.value
        }
        XCTAssertEqual(board.policy(for: id).autoKeep, .on)
        XCTAssertEqual(board.startOffsetSeconds(for: id), 30)
        XCTAssertTrue(board.removesSelfPromotion(id))
        XCTAssertEqual(board.showPlaybackSpeed(for: id), 1.5)

        // An edit from the screen builds on the new values rather than the ones it loaded.
        XCTAssertTrue(board.update(id, autoPrepare: .off))
        await board.settle()
        let store = try XCTUnwrap(rig.model.store)
        let saved = try await store.feedAutomationPolicy(for: ItemID(rawValue: id))
        XCTAssertEqual(saved.autoKeep, .on)
        XCTAssertEqual(saved.autoPrepare, .off)
        let moved = await board.setStartOffsetSeconds(45, for: id)
        XCTAssertEqual(moved?.seconds, 45, "the board holds the revision the command saved")
    }

    func testSelfPromotionSwitchRefreshesThePrepareAgainOffers() async throws {
        let rig = try await makeRig("ctl-show-prepare-again")
        let id = rig.podcastID
        let board = WiltedMacFeedPolicyBoard(model: rig.model)
        await board.reload()
        for on in [true, false] {
            rig.model.prepareAgainCandidates = ["stale": try prepareAgainCandidate("stale")]
            let generation = rig.model.prepareAgainRefreshGeneration
            XCTAssertTrue(board.setRemoveSelfPromotion(on, for: id))
            await rig.model.libraryFollowUps.drain()
            XCTAssertEqual(rig.model.prepareAgainRefreshGeneration, generation + 1, "refreshed for \(on)")
            XCTAssertTrue(rig.model.prepareAgainCandidates.isEmpty, "the stale offer is re-read for \(on)")
        }
        rig.model.prepareAgainCandidates = ["stale": try prepareAgainCandidate("stale")]
        let response = await rig.commands.execute(
            .showSet(feed: id, key: "remove-self-promotion", value: "on", confirm: false))
        XCTAssertTrue(response.ok, response.message)
        await rig.model.libraryFollowUps.drain()
        XCTAssertTrue(rig.model.prepareAgainCandidates.isEmpty)
    }

    // MARK: Test support

    private enum SettingsTestFailure: Error { case boom }

    func makeRig(_ name: String, preferences: UserDefaults? = nil) async throws -> Rig {
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let podcastURL = Self.podcastURL
        let podcastID = try ItemID.derivePodcastFeed(from: podcastURL)
        let article = try ArticleFeed(canonicalURL: Self.articleURL, title: "Settings News", createdAt: created)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory(name),
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: podcastID, canonicalURL: podcastURL, title: "Settings Show", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: podcastID, subscribedAt: created))
                try await store.save(articleFeed: article)
                try await store.save(subscription: PodcastSubscription(feedID: article.itemID, subscribedAt: created))
                return store
            },
            podcastDownloadTransportFactory: { StubPodcastDownloadTransport(events: []) },
            podcastPipelineRunnerFactory: { CancellingPodcastPipelineRunner() },
            podcastFeedClient: PodcastFeedClient(loader: FixedBodyLoader(body: Data())),
            preferences: preferences ?? WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return Rig(
            model: model, commands: WiltedMacControlCommands(model: model),
            podcastID: podcastID.rawValue, articleID: article.itemID.rawValue)
    }

    func showRows(_ rig: Rig, _ feed: String) async throws -> [WiltedMacControlSettingRow] {
        let response = await rig.commands.execute(.show(feed: feed))
        XCTAssertTrue(response.ok, response.message)
        return try XCTUnwrap(response.settings)
    }

    private func prepareAgainCandidate(_ id: String) throws -> PodcastPrepareAgainCandidate {
        let itemID = try ItemID(rawValue: id)
        let revision = try AudioRevision(
            itemID: itemID, revisionID: try RevisionID(rawValue: "rev-" + String(repeating: "b", count: 64)),
            durationSeconds: 12, byteCount: 5, contentHash: "sha256:" + String(repeating: "a", count: 64),
            mediaType: "audio/mpeg", createdAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_000)),
            schemaVersion: 3)
        return PodcastPrepareAgainCandidate(
            episodeID: itemID,
            readyRevision: StoredAudioRevision(revision: revision, mediaURL: URL(fileURLWithPath: "/dev/null")),
            isCut: true, keptTimeline: nil, sourceHash: nil,
            enclosureURL: try XCTUnwrap(URL(string: "https://media.example.test/\(id).mp3")))
    }
}
