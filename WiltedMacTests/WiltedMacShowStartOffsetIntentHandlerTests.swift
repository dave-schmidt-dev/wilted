import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedMac

@MainActor
final class WiltedMacShowStartOffsetIntentHandlerTests: XCTestCase {
    private actor BytesBox {
        var values: [String: Data] = [:]
        func value(for key: String) -> Data? { values[key] }
        func set(_ data: Data, for key: String) { values[key] = data }
    }

    func testStalePhoneEditReturnsConflictAndCurrentMacValue() async throws {
        let bytes = BytesBox()
        let offsetStore = makeStore(bytes)
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "owner")
        let feedID = try ItemID(rawValue: "offset-handler-feed")
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: offsetStore, transport: mac, ownerProvider: { "owner" }, feedValidator: { _ in true })
        let first = try LibraryIntent.setShowStartOffset(
            feedID: feedID, seconds: 45, basedOnRevision: 0, deviceID: "phone", id: "first-offset")
        let stale = try LibraryIntent.setShowStartOffset(
            feedID: feedID, seconds: 90, basedOnRevision: 0, deviceID: "phone", id: "stale-offset")

        let firstHandled = try await handler.applyIfOffset(first)
        let staleHandled = try await handler.applyIfOffset(stale)
        XCTAssertTrue(firstHandled)
        XCTAssertTrue(staleHandled)

        let outcomes = try await mac.intentOutcomes()
        XCTAssertEqual(outcomes.first(where: { $0.intentID == first.id })?.disposition, .applied)
        let conflict = try XCTUnwrap(outcomes.first(where: { $0.intentID == stale.id }))
        XCTAssertEqual(conflict.disposition, .rejected)
        XCTAssertEqual(conflict.reason, LibraryShowStartOffset.conflictReason)
        let offsets = try await offsetStore.offsets(owner: "owner")
        XCTAssertEqual(offsets[feedID.rawValue]?.seconds, 45)
    }

    func testAccountChangeDuringFeedValidationCannotApplyOldOwnerCommand() async throws {
        let bytes = BytesBox()
        let offsetStore = makeStore(bytes)
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "owner")
        let feedID = try ItemID(rawValue: "offset-handler-race-feed")
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: offsetStore, transport: mac,
            ownerProvider: { await mac.verifiedOwnerToken() },
            feedValidator: { _ in await mac.invalidateOperations(); return true })
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: feedID, seconds: 45, basedOnRevision: 0, deviceID: "phone", id: "old-owner-offset")

        do {
            _ = try await handler.applyIfOffset(intent)
            XCTFail("Expected the account-change fence to reject the old operation")
        } catch {
            XCTAssertEqual(error as? LibraryTransportError, .superseded)
        }

        let offsets = try await offsetStore.offsets(owner: "owner")
        let outcomes = try await mac.intentOutcomes()
        XCTAssertTrue(offsets.isEmpty)
        XCTAssertTrue(outcomes.isEmpty)
    }

    func testSupersededBeforeApplyLeavesNoStoreWriteAndNoOutcome() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let store = Self.store(bytes)
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: store, transport: mac, ownerProvider: { await mac.verifiedOwnerToken() },
            feedValidator: { _ in await mac.invalidateOperations(); return true })
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: ItemID(rawValue: "offset-fence-before"), seconds: 30, basedOnRevision: 0,
            deviceID: "phone", id: "offset-before-apply")

        await assertSuperseded { _ = try await handler.applyIfOffset(intent) }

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
        let feedID = try ItemID(rawValue: "offset-fence-after")
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: Self.store(bytes), transport: mac, ownerProvider: { await mac.verifiedOwnerToken() })
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: feedID, seconds: 30, basedOnRevision: 0, deviceID: "phone", id: "offset-after-apply")

        await assertSuperseded { _ = try await handler.applyIfOffset(intent) }
        let early = try await mac.intentOutcomes()
        XCTAssertTrue(early.isEmpty)

        await bytes.setAfterSave(nil)
        let restarted = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "owner")
        let retry = WiltedMacShowStartOffsetIntentHandler(
            store: Self.store(bytes), transport: restarted, ownerProvider: { await restarted.verifiedOwnerToken() })
        let handled = try await retry.applyIfOffset(intent)
        XCTAssertTrue(handled)
        let outcomes = try await restarted.intentOutcomes()
        XCTAssertEqual(outcomes.map(\.disposition), [.applied])
        let stored = try await Self.store(bytes).offsets(owner: "owner")
        XCTAssertEqual(stored[feedID.rawValue]?.revision, 1)
        let writes = await bytes.writes
        XCTAssertEqual(writes, 1)
    }

    func testSupersededAfterOnAppliedPublishesNoOutcome() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: Self.store(bytes), transport: mac, ownerProvider: { await mac.verifiedOwnerToken() },
            onApplied: { await mac.invalidateOperations() })
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: ItemID(rawValue: "offset-fence-on-applied"), seconds: 30, basedOnRevision: 0,
            deviceID: "phone", id: "offset-on-applied")

        await assertSuperseded { _ = try await handler.applyIfOffset(intent) }

        let outcomes = try await mac.intentOutcomes()
        XCTAssertTrue(outcomes.isEmpty)
    }

    func testPerRecordPublishFailureRepublishesStoredOutcome() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let inner = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let flaky = WiltedMacFlakyOutcomeTransport(inner: inner, budget: .init(failures: 1))
        let feedID = try ItemID(rawValue: "offset-publish-failure")
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: Self.store(bytes), transport: flaky, ownerProvider: { "owner" })
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: feedID, seconds: 30, basedOnRevision: 0, deviceID: "phone", id: "offset-publish-failure-id")

        do {
            _ = try await handler.applyIfOffset(intent)
            XCTFail("A failed outcome publish must throw so the intent is released")
        } catch {
            XCTAssertNotEqual(error as? LibraryTransportError, .superseded)
        }
        let early = try await inner.intentOutcomes()
        XCTAssertTrue(early.isEmpty)

        let handled = try await handler.applyIfOffset(intent)
        XCTAssertTrue(handled)
        let outcomes = try await inner.intentOutcomes()
        XCTAssertEqual(outcomes.map(\.disposition), [.applied])
        let stored = try await Self.store(bytes).offsets(owner: "owner")
        XCTAssertEqual(stored[feedID.rawValue]?.revision, 1)
    }

    func testSyncRestartDuringFeedValidationLeavesNoWriteAndNoPublish() async throws {
        let bytes = WiltedMacShowSettingBytes()
        let mac = InMemoryLibraryTransport(
            deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"), verifiedOwnerToken: "owner")
        let session = WiltedMacRestartableShowSettingSession(owner: "owner")
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: Self.store(bytes), transport: mac, ownerProvider: { "owner" },
            feedValidator: { _ in session.restart(); return true }, sessionSource: session.source)
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: ItemID(rawValue: "offset-restart"), seconds: 30, basedOnRevision: 0,
            deviceID: "phone", id: "offset-restart-id")

        await assertSuperseded { _ = try await handler.applyIfOffset(intent) }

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
        let handler = WiltedMacShowStartOffsetIntentHandler(
            store: Self.store(bytes), transport: mac, ownerProvider: { "owner" }, sessionSource: session.boundSource())
        session.restart()  // the old session's handler has not started executing yet
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: ItemID(rawValue: "offset-late"), seconds: 30, basedOnRevision: 0,
            deviceID: "phone", id: "offset-late-id")

        await assertSuperseded { _ = try await handler.applyIfOffset(intent) }

        let writes = await bytes.writes
        let outcomes = try await mac.intentOutcomes()
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(outcomes.isEmpty, "a handler of the old session must not publish through its old transport")
    }

    private static func store(_ bytes: WiltedMacShowSettingBytes) -> WiltedMacShowStartOffsetStore {
        WiltedMacShowStartOffsetStore(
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

    private func makeStore(_ bytes: BytesBox) -> WiltedMacShowStartOffsetStore {
        WiltedMacShowStartOffsetStore(
            loadBytes: { await bytes.value(for: $0) },
            saveBytes: { await bytes.set($1, for: $0) })
    }
}
