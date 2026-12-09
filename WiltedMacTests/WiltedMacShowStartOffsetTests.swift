import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacShowStartOffsetTests: XCTestCase {
    func testResetAllPersistsAndUndoRestoresThePerShowOffset() async throws {
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let url = URL(string: "https://offset.example.test/feed.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: url)
        let feed = try PodcastFeed(itemID: feedID, canonicalURL: url, title: "Offset Show", createdAt: created)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("show-start-offset-reset"),
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: feed)
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        let saved = await board.setStartOffsetSeconds(45, for: feedID.rawValue)
        XCTAssertEqual(saved?.seconds, 45)
        XCTAssertEqual(board.customizedSettingNames(for: feedID.rawValue), ["Start new episodes at"])
        let undo = try XCTUnwrap(board.resetAllOverrides(for: feedID.rawValue))
        await board.showStartOffsetEditTasks[feedID.rawValue]?.value
        XCTAssertEqual(board.startOffsetSeconds(for: feedID.rawValue), 0)

        let restored = await board.undoResetAllOverrides(undo)
        XCTAssertTrue(restored)
        XCTAssertEqual(board.startOffsetSeconds(for: feedID.rawValue), 45)
        let store = try XCTUnwrap(model.store)
        let savedOffsets = try await WiltedMacShowStartOffsetStore(store: store).offsets(owner: "local-library")
        XCTAssertEqual(savedOffsets[feedID.rawValue]?.seconds, 45)
    }

    func testUndoDoesNotOverwriteAnOffsetEditedAfterReset() async throws {
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let url = URL(string: "https://offset-later.example.test/feed.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: url)
        let feed = try PodcastFeed(itemID: feedID, canonicalURL: url, title: "Offset Show", createdAt: created)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("show-start-offset-later-edit"),
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: feed)
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        _ = await board.setStartOffsetSeconds(45, for: feedID.rawValue)
        let undo = try XCTUnwrap(board.resetAllOverrides(for: feedID.rawValue))
        await board.showStartOffsetEditTasks[feedID.rawValue]?.value
        _ = await board.setStartOffsetSeconds(90, for: feedID.rawValue)

        let restored = await board.undoResetAllOverrides(undo)
        XCTAssertTrue(restored)
        XCTAssertEqual(board.startOffsetSeconds(for: feedID.rawValue), 90)
    }

    // MARK: - Shared fence and serialized store

    func testConcurrentMacEditAndPhoneCommandApplyExactlyOneStartOffset() async throws {
        let (model, board, feedID) = try await makeBoardModel("concurrent-offset")
        let store = try XCTUnwrap(model.store)
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "local-library")
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: WiltedMacShowStartOffsetStore(store: store), transport: mac,
            ownerProvider: { "local-library" })
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: feedID, seconds: 90, basedOnRevision: 0, deviceID: "phone", id: "concurrent-offset-intent")

        async let edit = board.setStartOffsetSeconds(45, for: feedID.rawValue)
        async let phone = handler.applyIfOffset(intent)
        let (edited, handled) = try await (edit, phone)

        XCTAssertTrue(handled)
        let outcomes = try await mac.intentOutcomes()
        let phoneApplied = outcomes.first?.disposition == .applied
        XCTAssertEqual((edited == nil ? 0 : 1) + (phoneApplied ? 1 : 0), 1)
        let stored = try await WiltedMacShowStartOffsetStore(store: store).offsets(owner: "local-library")
        XCTAssertEqual(stored[feedID.rawValue]?.revision, 1)
    }

    func testConcurrentMacEditAndPhoneCommandApplyExactlyOnePlaybackSpeed() async throws {
        let (model, board, feedID) = try await makeBoardModel("concurrent-speed")
        let store = try XCTUnwrap(model.store)
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "local-library")
        let handler = WiltedMacShowPlaybackSpeedIntentHandler(
            store: WiltedMacShowPlaybackSpeedStore(store: store), transport: mac,
            ownerProvider: { "local-library" })
        let intent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: feedID, speed: 1.5, basedOnRevision: 0, deviceID: "phone", id: "concurrent-speed-intent")

        async let edit = board.setShowPlaybackSpeed(1.25, for: feedID.rawValue)
        async let phone = handler.applyIfShowPlaybackSpeed(intent)
        let (edited, handled) = try await (edit, phone)

        XCTAssertTrue(handled)
        let outcomes = try await mac.intentOutcomes()
        let phoneApplied = outcomes.first?.disposition == .applied
        XCTAssertEqual((edited == nil ? 0 : 1) + (phoneApplied ? 1 : 0), 1)
        let stored = try await WiltedMacShowPlaybackSpeedStore(store: store).speeds(owner: "local-library")
        XCTAssertEqual(stored[feedID.rawValue]?.revision, 1)
    }

    func testMacStartOffsetEditIsRefusedAfterASyncRestartBetweenFenceAndWrite() async throws {
        let (model, board, feedID) = try await makeBoardModel("restart-offset")
        let store = try XCTUnwrap(model.store)
        try startSync(model, device: "first")
        board.beforeShowSettingWrite = { [unowned self] in try? self.startSync(model, device: "second") }

        let saved = await board.setStartOffsetSeconds(45, for: feedID.rawValue)

        XCTAssertNil(saved)
        let stored = try await WiltedMacShowStartOffsetStore(store: store).offsets(owner: "local-library")
        XCTAssertNil(stored[feedID.rawValue])
    }

    func testMacPlaybackSpeedEditIsRefusedAfterASyncRestartBetweenFenceAndWrite() async throws {
        let (model, board, feedID) = try await makeBoardModel("restart-speed")
        let store = try XCTUnwrap(model.store)
        try startSync(model, device: "first")
        board.beforeShowSettingWrite = { [unowned self] in try? self.startSync(model, device: "second") }

        let saved = await board.setShowPlaybackSpeed(1.25, for: feedID.rawValue)

        XCTAssertNil(saved)
        let stored = try await WiltedMacShowPlaybackSpeedStore(store: store).speeds(owner: "local-library")
        XCTAssertNil(stored[feedID.rawValue])
    }

    func testFenceIsRefusedWhenTheLiveOwnerDiffersFromTheOwnerTheEditRead() async throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("show-setting-owner-mismatch"),
            storeBootstrap: { try LocalLibraryStore(url: $0) }, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let fixture = WiltedMacLibraryAccountFixture()
        let transport = InMemoryLibraryTransport(deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"))
        XCTAssertTrue(model.startLibrarySyncIfEnabled(
            environment: ["WILTED_LIBRARY_SYNC": "1"], transport: transport, debounce: .seconds(3600),
            account: fixture.source))
        let account = try XCTUnwrap(model.librarySyncController?.account)
        XCTAssertNil(account.approvedPublicationOwner)
        fixture.signIn(recordName: "_a71c-raw-icloud-owner-record")
        for _ in 0..<200 where account.approvedPublicationOwner == nil { try await Task.sleep(for: .milliseconds(20)) }
        let live = try XCTUnwrap(account.approvedPublicationOwner, "an empty library approves the first sign-in")

        do {
            _ = try await model.showSettingFence(owner: "stale-owner-read-before-account-change")
            XCTFail("fence validated an owner other than the one the store would write under")
        } catch { XCTAssertEqual(error as? LibraryTransportError, .superseded) }
        let matching = try await model.showSettingFence(owner: live)
        XCTAssertEqual(matching.owner, live)
    }

    func testSessionReadingIsSupersededWhenARestartHappensDuringTheGenerationAwait() async throws {
        let (model, _, _) = try await makeBoardModel("restart-during-generation")
        try startSync(model, device: "first")
        let before = await model.showSettingSession(owner: "local-library")
        XCTAssertFalse(before.isSuperseded)

        let during = await model.showSettingSession(owner: "local-library", generation: { controller in
            let generation = await controller.publisher.currentOperationGeneration()
            try? self.startSync(model, device: "second")  // the session is replaced mid-read
            return generation
        })

        XCTAssertTrue(during.isSuperseded, "a reading taken across a restart must not look current")
        let after = await model.showSettingSession(owner: "local-library")
        XCTAssertFalse(after.isSuperseded)
    }

    func testSessionReadingIsSupersededWhenTheOwnerChangesDuringTheGenerationAwait() async throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("show-setting-owner-change"),
            storeBootstrap: { try LocalLibraryStore(url: $0) }, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let fixture = WiltedMacLibraryAccountFixture()
        let transport = InMemoryLibraryTransport(deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"))
        XCTAssertTrue(model.startLibrarySyncIfEnabled(
            environment: ["WILTED_LIBRARY_SYNC": "1"], transport: transport, debounce: .seconds(3600),
            account: fixture.source))
        let account = try XCTUnwrap(model.librarySyncController?.account)
        fixture.signIn(recordName: "_owner-change-first")
        for _ in 0..<200 where account.approvedPublicationOwner == nil { try await Task.sleep(for: .milliseconds(20)) }
        let live = try XCTUnwrap(account.approvedPublicationOwner)

        let during = await model.showSettingSession(owner: live, generation: { controller in
            let generation = await controller.publisher.currentOperationGeneration()
            fixture.emit(.quarantineRequired)  // the approved owner changes mid-read
            for _ in 0..<200 where account.approvedPublicationOwner == live { try? await Task.sleep(for: .milliseconds(20)) }
            return generation
        })

        XCTAssertNotEqual(account.approvedPublicationOwner, live, "the owner really changed")
        XCTAssertTrue(during.isSuperseded, "a reading taken across an owner change must not look current")
    }

    private func startSync(_ model: WiltedMacModel, device: String) throws {
        let transport = InMemoryLibraryTransport(deviceID: device, server: InMemoryLibraryServer(writerDeviceID: device))
        XCTAssertTrue(model.startLibrarySyncIfEnabled(
            environment: ["WILTED_LIBRARY_SYNC": "1"], transport: transport, debounce: .seconds(3600)))
    }

    private func makeBoardModel(_ name: String) async throws -> (WiltedMacModel, WiltedMacFeedPolicyBoard, ItemID) {
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let url = URL(string: "https://\(name).example.test/feed.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: url)
        let feed = try PodcastFeed(itemID: feedID, canonicalURL: url, title: "Fence Show", createdAt: created)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("show-setting-\(name)"),
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: feed)
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        return (model, board, feedID)
    }
}
