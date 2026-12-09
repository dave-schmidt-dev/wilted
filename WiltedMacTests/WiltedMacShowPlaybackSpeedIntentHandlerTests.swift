import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedMac

@MainActor
final class WiltedMacShowPlaybackSpeedIntentHandlerTests: XCTestCase {
    private actor BytesBox {
        var values: [String: Data] = [:]
        func value(for key: String) -> Data? { values[key] }
        func set(_ data: Data, for key: String) { values[key] = data }
    }

    func testPhoneRevisionConflictReturnsOutcomeAndKeepsMacAuthority() async throws {
        let bytes = BytesBox()
        let speedStore = WiltedMacShowPlaybackSpeedStore(
            loadBytes: { await bytes.value(for: $0) }, saveBytes: { await bytes.set($1, for: $0) })
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "owner")
        let feed = try ItemID(rawValue: "speed-handler-feed")
        let handler = WiltedMacShowPlaybackSpeedIntentHandler(
            store: speedStore, transport: mac, ownerProvider: { "owner" }, feedValidator: { _ in true })
        let accepted = try LibraryIntent.setShowPlaybackSpeed(
            feedID: feed, speed: 1.5, basedOnRevision: 0, deviceID: "phone", id: "speed-first")
        let stale = try LibraryIntent.setShowPlaybackSpeed(
            feedID: feed, speed: 1.75, basedOnRevision: 0, deviceID: "phone", id: "speed-stale")

        let acceptedHandled = try await handler.applyIfShowPlaybackSpeed(accepted)
        let staleHandled = try await handler.applyIfShowPlaybackSpeed(stale)
        XCTAssertTrue(acceptedHandled)
        XCTAssertTrue(staleHandled)
        let outcomes = try await mac.intentOutcomes()
        XCTAssertEqual(outcomes.first(where: { $0.intentID == accepted.id })?.disposition, .applied)
        let conflict = try XCTUnwrap(outcomes.first(where: { $0.intentID == stale.id }))
        XCTAssertEqual(conflict.disposition, .rejected)
        XCTAssertEqual(conflict.reason, WiltedMacShowPlaybackSpeedIntentHandler.conflictReason)
        let authoritative = try await speedStore.speeds(owner: "owner")
        XCTAssertEqual(authoritative[feed.rawValue]?.speed, 1.5)
    }

    func testSupersededBeforeApplyLeavesNoStoreWriteAndNoOutcome() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let store = Self.store(bytes)
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let handler = WiltedMacShowPlaybackSpeedIntentHandler(
            store: store, transport: mac, ownerProvider: { await mac.verifiedOwnerToken() },
            feedValidator: { _ in await mac.invalidateOperations(); return true })
        let intent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: ItemID(rawValue: "speed-fence-before"), speed: 1.5, basedOnRevision: 0,
            deviceID: "phone", id: "speed-before-apply")

        await assertSuperseded { _ = try await handler.applyIfShowPlaybackSpeed(intent) }

        let writes = await bytes.writes
        let outcomes = try await mac.intentOutcomes()
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(outcomes.isEmpty)
    }

    func testSupersededAfterApplyPublishesNoOutcomeAndRetryReturnsCachedReceipt() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "owner")
        await bytes.setAfterSave { await mac.invalidateOperations() }
        let feedID = try ItemID(rawValue: "speed-fence-after")
        let handler = WiltedMacShowPlaybackSpeedIntentHandler(
            store: Self.store(bytes), transport: mac, ownerProvider: { await mac.verifiedOwnerToken() })
        let intent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: feedID, speed: 1.5, basedOnRevision: 0, deviceID: "phone", id: "speed-after-apply")

        await assertSuperseded { _ = try await handler.applyIfShowPlaybackSpeed(intent) }
        let early = try await mac.intentOutcomes()
        XCTAssertTrue(early.isEmpty)

        await bytes.setAfterSave(nil)
        let restarted = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "owner")
        let retry = WiltedMacShowPlaybackSpeedIntentHandler(
            store: Self.store(bytes), transport: restarted, ownerProvider: { await restarted.verifiedOwnerToken() })
        let handled = try await retry.applyIfShowPlaybackSpeed(intent)
        XCTAssertTrue(handled)
        let outcomes = try await restarted.intentOutcomes()
        XCTAssertEqual(outcomes.map(\.disposition), [.applied])
        let stored = try await Self.store(bytes).speeds(owner: "owner")
        XCTAssertEqual(stored[feedID.rawValue]?.revision, 1)
        let writes = await bytes.writes
        XCTAssertEqual(writes, 1)
    }

    func testSupersededAfterOnAppliedPublishesNoOutcome() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let handler = WiltedMacShowPlaybackSpeedIntentHandler(
            store: Self.store(bytes), transport: mac, ownerProvider: { await mac.verifiedOwnerToken() },
            onApplied: { await mac.invalidateOperations() })
        let intent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: ItemID(rawValue: "speed-fence-on-applied"), speed: 1.5, basedOnRevision: 0,
            deviceID: "phone", id: "speed-on-applied")

        await assertSuperseded { _ = try await handler.applyIfShowPlaybackSpeed(intent) }

        let outcomes = try await mac.intentOutcomes()
        XCTAssertTrue(outcomes.isEmpty)
    }

    func testPerRecordPublishFailureRepublishesStoredOutcome() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let inner = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let flaky = WiltedMacFlakyOutcomeTransport(inner: inner, budget: .init(failures: 1))
        let feedID = try ItemID(rawValue: "speed-publish-failure")
        let handler = WiltedMacShowPlaybackSpeedIntentHandler(
            store: Self.store(bytes), transport: flaky, ownerProvider: { "owner" })
        let intent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: feedID, speed: 1.5, basedOnRevision: 0, deviceID: "phone", id: "speed-publish-failure-id")

        do {
            _ = try await handler.applyIfShowPlaybackSpeed(intent)
            XCTFail("A failed outcome publish must throw so the intent is released")
        } catch {
            XCTAssertNotEqual(error as? LibraryTransportError, .superseded)
        }
        let early = try await inner.intentOutcomes()
        XCTAssertTrue(early.isEmpty)

        let handled = try await handler.applyIfShowPlaybackSpeed(intent)
        XCTAssertTrue(handled)
        let outcomes = try await inner.intentOutcomes()
        XCTAssertEqual(outcomes.map(\.disposition), [.applied])
        let stored = try await Self.store(bytes).speeds(owner: "owner")
        XCTAssertEqual(stored[feedID.rawValue]?.revision, 1)
    }

    func testSyncRestartDuringFeedValidationLeavesNoWriteAndNoPublish() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let session = WiltedMacRestartableShowSettingSession(owner: "owner")
        let handler = WiltedMacShowPlaybackSpeedIntentHandler(
            store: Self.store(bytes), transport: mac, ownerProvider: { "owner" },
            feedValidator: { _ in session.restart(); return true }, sessionSource: session.source)
        let intent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: ItemID(rawValue: "speed-restart"), speed: 1.5, basedOnRevision: 0,
            deviceID: "phone", id: "speed-restart-id")

        await assertSuperseded { _ = try await handler.applyIfShowPlaybackSpeed(intent) }

        let writes = await bytes.writes
        let outcomes = try await mac.intentOutcomes()
        XCTAssertEqual(writes, 0, "the old session must not write after a restart")
        XCTAssertTrue(outcomes.isEmpty, "the old session must not publish after a restart")
    }

    func testHandlerFromBeforeARestartIsSupersededWhenItStartsAfterTheRestart() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let session = WiltedMacRestartableShowSettingSession(owner: "owner")
        let handler = WiltedMacShowPlaybackSpeedIntentHandler(
            store: Self.store(bytes), transport: mac, ownerProvider: { "owner" }, sessionSource: session.boundSource())
        session.restart()  // the old session's handler has not started executing yet
        let intent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: ItemID(rawValue: "speed-late"), speed: 1.5, basedOnRevision: 0,
            deviceID: "phone", id: "speed-late-id")

        await assertSuperseded { _ = try await handler.applyIfShowPlaybackSpeed(intent) }

        let writes = await bytes.writes
        let outcomes = try await mac.intentOutcomes()
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(outcomes.isEmpty, "a handler of the old session must not publish through its old transport")
    }

    private static func store(_ bytes: WiltedMacShowSettingBytes) -> WiltedMacShowPlaybackSpeedStore {
        WiltedMacShowPlaybackSpeedStore(
            loadBytes: { await bytes.value(for: $0) }, saveBytes: { await bytes.set($1, for: $0) })
    }

    private func assertSuperseded(
        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("Expected the fence to supersede the command", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? LibraryTransportError, .superseded, file: file, line: line)
        }
    }
}
