import CloudKit
import Foundation
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac

/// The Mac's show-setting handlers over the production CloudKit transport and the shared command
/// round fixture (`CommandRoundScenario`, compiled into this bundle). Per-record results are asserted
/// per feature; only an account change fails a whole batch.
///
/// TODO(Task 3.2, held on the upstream Mac receipts task): the media cases "phone records are accepted
/// once" and "withdrawn once after reconcile" are not written here yet.
final class WiltedMacFeatureBoundaryTests: XCTestCase {
    private let mapper = LibraryRecordMapper()
    private let offsetFeed = try! ItemID(rawValue: "feed-offset")
    private let speedFeed = try! ItemID(rawValue: "feed-speed")
    private let decided = Date(timeIntervalSince1970: 1_000)

    private func offsetIntent(_ id: String, seconds: Double = 45, revision: Int64 = 0) throws -> LibraryIntent {
        try .setShowStartOffset(feedID: offsetFeed, seconds: seconds, basedOnRevision: revision,
                                deviceID: "phone", createdAt: decided, id: id)
    }

    private func speedIntent(_ id: String) throws -> LibraryIntent {
        try .setShowPlaybackSpeed(feedID: speedFeed, speed: 1.5, basedOnRevision: 0,
                                  deviceID: "phone", createdAt: decided, id: id)
    }

    private func offsetHandler(
        _ transport: CountingLibraryTransport, bytes: WiltedMacShowSettingBytes, now: Date? = nil
    ) -> WiltedMacShowStartOffsetIntentHandler {
        let at = now ?? decided
        return WiltedMacShowStartOffsetIntentHandler(
            store: WiltedMacShowStartOffsetStore(
                loadBytes: { await bytes.value(for: $0) }, saveBytes: { await bytes.set($1, for: $0) }),
            transport: transport, ownerProvider: { await transport.verifiedOwnerToken() }, now: { at })
    }

    private func speedHandler(
        _ transport: CountingLibraryTransport, bytes: WiltedMacShowSettingBytes
    ) -> WiltedMacShowPlaybackSpeedIntentHandler {
        WiltedMacShowPlaybackSpeedIntentHandler(
            store: WiltedMacShowPlaybackSpeedStore(
                loadBytes: { await bytes.value(for: $0) }, saveBytes: { await bytes.set($1, for: $0) }),
            transport: transport, ownerProvider: { await transport.verifiedOwnerToken() }, now: { [decided] in decided })
    }

    private func assertAccountChanged(_ error: Error, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        guard case CloudKitSyncError.accountChanged = error else {
            return XCTFail("expected accountChanged, got \(error) \(message)", file: file, line: line)
        }
    }

    private func assertNoOutcomeAnywhere(_ scenario: CommandRoundScenario, file: StaticString = #filePath, line: UInt = #line) async {
        let outcomes = await scenario.allRecords(ofType: .outcome)
        let indexes = await scenario.allRecords(ofType: .outcomeIndex)
        XCTAssertTrue(outcomes.isEmpty, "no outcome exists under either account", file: file, line: line)
        XCTAssertTrue(indexes.isEmpty, "no outcome index exists under either account", file: file, line: line)
    }

    private func restoreOwner(_ scenario: CommandRoundScenario) async {
        await scenario.server.switchOwner(to: InMemoryCloudKitServer.defaultOwnerToken, notifyDrivers: false)
    }

    // MARK: - Account switch mid-round

    func testAnAccountSwitchAfterTheOffsetIsSavedPublishesNoOutcome() async throws {
        let scenario = try await CommandRoundScenario()
        let bytes = WiltedMacShowSettingBytes()
        await bytes.setAfterSave(scenario.switchOwnerAction(for: scenario.mac))
        let handler = offsetHandler(scenario.mac.counted, bytes: bytes)
        let before = scenario.mac.driverLog.snapshot

        do {
            _ = try await handler.applyIfOffset(try offsetIntent("offset-switch"))
            XCTFail("expected the account change to stop the command")
        } catch {
            XCTAssertEqual(error as? LibraryTransportError, .superseded, "the fence refuses before any publish: \(error)")
        }

        let sent = scenario.mac.driverLog.snapshot.since(before)[.sendChanges]
        XCTAssertEqual(sent, 0, "the Mac wrote nothing after the switch: \(scenario.mac.driverLog.snapshot.since(before))")
        await assertNoOutcomeAnywhere(scenario)
        await restoreOwner(scenario)
    }

    func testAnAccountSwitchAfterTheSpeedIsSavedPublishesNoOutcome() async throws {
        let scenario = try await CommandRoundScenario()
        let bytes = WiltedMacShowSettingBytes()
        await bytes.setAfterSave(scenario.switchOwnerAction(for: scenario.mac))
        let handler = speedHandler(scenario.mac.counted, bytes: bytes)
        let before = scenario.mac.driverLog.snapshot

        do {
            _ = try await handler.applyIfShowPlaybackSpeed(try speedIntent("speed-switch"))
            XCTFail("expected the account change to stop the command")
        } catch {
            XCTAssertEqual(error as? LibraryTransportError, .superseded, "the fence refuses before any publish: \(error)")
        }

        let sent = scenario.mac.driverLog.snapshot.since(before)[.sendChanges]
        XCTAssertEqual(sent, 0, "the Mac wrote nothing after the switch: \(scenario.mac.driverLog.snapshot.since(before))")
        await assertNoOutcomeAnywhere(scenario)
        await restoreOwner(scenario)
    }

    func testAnAccountSwitchWhileTheOffsetOutcomeIsBeingPublishedThrowsAndWritesNothing() async throws {
        let scenario = try await CommandRoundScenario()
        let intent = try offsetIntent("offset-publish-switch")
        let outcomeName = try mapper.recordID(outcome: try .applied(for: intent, at: decided)).recordName
        await scenario.server.scriptRecordFailure(
            recordName: outcomeName, code: .constraintViolation, beforeFailing: scenario.switchOwnerAction(for: scenario.mac))
        let handler = offsetHandler(scenario.mac.counted, bytes: WiltedMacShowSettingBytes())
        let before = scenario.mac.driverLog.snapshot

        do {
            _ = try await handler.applyIfOffset(intent)
            XCTFail("expected the account change")
        } catch { assertAccountChanged(error) }

        let sent = scenario.mac.driverLog.snapshot.since(before)[.sendChanges]
        XCTAssertEqual(sent, 0, "a cold writer reads stored outcomes first and the switch lands in that read")
        await assertNoOutcomeAnywhere(scenario)
        await restoreOwner(scenario)
    }

    // MARK: - Replay keeps the stored copy

    func testAReplayedOffsetIntentWithAStoredOutcomeGetsTheStoredCopyAndNoOverwrite() async throws {
        let scenario = try await CommandRoundScenario()
        let intent = try offsetIntent("offset-replay")
        let first = offsetHandler(scenario.mac.counted, bytes: WiltedMacShowSettingBytes(), now: decided)
        let handledFirst = try await first.applyIfOffset(intent)
        XCTAssertTrue(handledFirst)
        let stored = await scenario.allRecords(ofType: .outcome)
        XCTAssertEqual(stored.count, 1)

        // A second Mac process with no memory of the first: cold caches and an empty receipt store, so it
        // applies the intent again and decides at a later time. The server copy must win.
        let cold = try CommandRoundDevice(deviceID: "mac", writer: true, server: scenario.server, clock: scenario.clock)
        try await cold.start()
        await cold.counted.track(devices: ["phone"], entries: [])
        let replay = offsetHandler(cold.counted, bytes: WiltedMacShowSettingBytes(), now: decided.addingTimeInterval(500))
        let handledReplay = try await replay.applyIfOffset(intent)
        XCTAssertTrue(handledReplay)

        let after = await scenario.allRecords(ofType: .outcome)
        XCTAssertEqual(after.map(\.recordID), stored.map(\.recordID))
        XCTAssertEqual(after.map(\.recordChangeTag), stored.map(\.recordChangeTag), "the stored outcome was not rewritten")
        let read = try await scenario.phone.counted.intentOutcomes()
        XCTAssertEqual(read.map(\.intentID), [intent.id])
        XCTAssertEqual(read.first?.decidedAt, decided, "the phone reads the first decision, not the replayed one")
        XCTAssertEqual(read.first?.disposition, .applied)
        // The one write is the outcome index merge a restarted Mac repairs; the outcome record itself is not sent.
        XCTAssertEqual(cold.driverLog.snapshot.requested(for: .sendChanges), [1], "\(cold.observation)")
        let index = await scenario.server.record(for: try mapper.recordID(outcomeIndexFor: "phone"))
        guard let index, case let .outcomeIndex(listed)? = try? mapper.decode(index) else { return XCTFail("no outcome index") }
        XCTAssertEqual(listed.intentIDs, [intent.id], "the index lists the intent once")
    }

    func testAContradictingOutcomeForAStoredSettingIntentReturnsTheStoredAnswerPerRecord() async throws {
        let scenario = try await CommandRoundScenario()
        let intent = try speedIntent("speed-contradiction")
        let applied = try IntentOutcome.applied(for: intent, at: decided)
        let firstResult = try await scenario.mac.counted.publishIntentOutcomes([applied])
        XCTAssertNoThrow(try firstResult[intent.id]?.get())
        let stored = await scenario.allRecords(ofType: .outcome)

        let cold = try CommandRoundDevice(deviceID: "mac", writer: true, server: scenario.server, clock: scenario.clock)
        try await cold.start()
        let contradiction = try IntentOutcome.rejected(
            for: intent, reason: WiltedMacShowPlaybackSpeedIntentHandler.conflictReason, at: decided.addingTimeInterval(500))
        let kept = try await cold.transport.publishOutcomesKeepingFirst([contradiction])

        guard case let .success(keptOutcome)? = kept[intent.id] else { return XCTFail("expected the stored copy, got \(kept)") }
        XCTAssertEqual(keptOutcome, applied, "the server's copy is returned, not the contradicting one")
        let after = await scenario.allRecords(ofType: .outcome)
        XCTAssertEqual(after.map(\.recordChangeTag), stored.map(\.recordChangeTag), "create-only: no overwrite")
        XCTAssertEqual(cold.driverLog.snapshot.requested(for: .sendChanges), [1], "only the index merge is written: \(cold.observation)")
    }

    // MARK: - Reapply

    func testAReapplyIsANewIntentIDAndTheOldRejectionStaysStored() async throws {
        let scenario = try await CommandRoundScenario()
        let handler = offsetHandler(scenario.mac.counted, bytes: WiltedMacShowSettingBytes())
        let first = try offsetIntent("offset-a", seconds: 45, revision: 0)
        let stale = try offsetIntent("offset-b", seconds: 90, revision: 0)
        let reapply = try offsetIntent("offset-c", seconds: 90, revision: 1)
        for intent in [first, stale, reapply] {
            let handled = try await handler.applyIfOffset(intent)
            XCTAssertTrue(handled, intent.id)
        }

        let outcomes = Dictionary(uniqueKeysWithValues: try await scenario.phone.counted.intentOutcomes().map { ($0.intentID, $0) })
        XCTAssertEqual(Set(outcomes.keys), ["offset-a", "offset-b", "offset-c"], "one outcome record per intent id")
        XCTAssertEqual(outcomes["offset-a"]?.disposition, .applied)
        XCTAssertEqual(outcomes["offset-b"]?.disposition, .rejected)
        XCTAssertEqual(outcomes["offset-b"]?.reason, LibraryShowStartOffset.conflictReason, "the stale edit keeps its conflict")
        XCTAssertEqual(outcomes["offset-c"]?.disposition, .applied, "the new id is applied on the current revision")
        let records = await scenario.allRecords(ofType: .outcome)
        XCTAssertEqual(records.count, 3)
    }

    // MARK: - Per-record results

    func testOneRefusedSettingIntentFailsOnlyItsOwnRecordAndNeverTheBatch() async throws {
        let scenario = try await CommandRoundScenario()
        let offset = try offsetIntent("offset-batch")
        let speed = try speedIntent("speed-batch")
        let decision = scenario.intents[0]
        // An intent is written without a prior read, so the scripted refusal meets the save itself.
        await scenario.server.scriptRecordFailure(
            recordName: try mapper.recordID(intent: speed).recordName, code: .serverRejectedRequest)

        let results = try await scenario.phone.counted.send(intents: [offset, speed, decision])

        XCTAssertEqual(Set(results.keys), [offset.id, speed.id, decision.id], "every intent has its own result")
        XCTAssertNoThrow(try results[offset.id]?.get(), "offset: \(String(describing: results[offset.id]))")
        XCTAssertNoThrow(try results[decision.id]?.get(), "decision: \(String(describing: results[decision.id]))")
        if case .success? = results[speed.id] { XCTFail("the refused speed intent reported success") }
        let stored = await scenario.allRecords(ofType: .intent)
        XCTAssertEqual(Set(stored.map(\.recordID.recordName)),
                       Set([try mapper.recordID(intent: offset), try mapper.recordID(intent: decision)].map(\.recordName)),
                       "only the two accepted intents exist")
        let seen = Set(try await scenario.mac.counted.poll([.intents]).intents.map(\.id))
        XCTAssertEqual(seen, [offset.id, decision.id], "the Mac is never told about an intent that was not stored")

        let retry = try await scenario.phone.counted.send(intents: [speed])
        XCTAssertNoThrow(try retry[speed.id]?.get(), "the next send repairs only the refused record")
        let all = await scenario.allRecords(ofType: .intent)
        XCTAssertEqual(all.count, 3)
    }

    func testOneMixedOutcomeBatchAnswersEveryFeatureWithItsOwnSuccess() async throws {
        let scenario = try await CommandRoundScenario()
        let offset = try IntentOutcome.applied(for: try offsetIntent("offset-mixed"), at: decided)
        let speed = try IntentOutcome.rejected(
            for: try speedIntent("speed-mixed"), reason: WiltedMacShowPlaybackSpeedIntentHandler.conflictReason, at: decided)
        let decision = try scenario.outcomes()[0]

        let round = try await scenario.phase {
            let results = try await scenario.mac.counted.publishIntentOutcomes([offset, speed, decision])
            XCTAssertEqual(Set(results.keys), [offset.intentID, speed.intentID, decision.intentID])
            for (id, result) in results { XCTAssertNoThrow(try result.get(), id) }
        }

        XCTAssertEqual(round.mac.app, LibraryTransportCallCounts(calls: ["publishIntentOutcomes": 1]), "\(round)")
        XCTAssertEqual(round.mac.driver.requested(for: .sendChanges), [3, 1], "one records request and one index request: \(round)")
        let read = try await scenario.phone.counted.intentOutcomes()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: read.map { ($0.intentID, $0.disposition) }),
                       [offset.intentID: .applied, speed.intentID: .rejected, decision.intentID: .applied])
    }
}
