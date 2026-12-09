import CloudKit
import Foundation
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// The Mac's media acknowledgment handling over the production CloudKit transport and the shared
/// command round fixture: phone `mediaCached` records are accepted durably once, before the ledger
/// records them, and a withdrawal is published once and only after the launch's first reconcile.
@MainActor
extension WiltedMacFeatureBoundaryTests {
    private struct MediaRig {
        let scenario: CommandRoundScenario
        let source: ScriptedAudioSource
        let clock: MutableClock
        let directory: URL
        let entries: [ItemID]
        var accountingURL: URL { directory.appendingPathComponent("media-accounting.json") }
    }

    private func mediaRig(_ name: String) async throws -> MediaRig {
        let scenario = try await CommandRoundScenario()
        let source = ScriptedAudioSource()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_000))
        let directory = wiltedTemporaryDirectory(name)
        var entries: [ItemID] = []
        for index in 1...2 {
            let entry = try ItemID(rawValue: "episode-\(index)")
            let file = directory.appendingPathComponent("\(entry.rawValue)-rev-1.m4a")
            try Data(repeating: UInt8(index), count: 4_096).write(to: file)
            source.set(entry, WiltedMacReadyAudio(
                revisionID: try RevisionID(rawValue: "rev-1"), contentHash: try MediaHash.sha256(fileAt: file),
                byteCount: 4_096, mediaType: "audio/mp4", durationSeconds: 60, fileURL: file,
                preparation: LibraryMediaPreparation(preparedAt: Timestamp(clock.now))))
            source.setQueued(entry, true)
            entries.append(entry)
        }
        return MediaRig(scenario: scenario, source: source, clock: clock, directory: directory, entries: entries)
    }

    private func mediaRuntime(_ rig: MediaRig) -> WiltedMacInboundRuntime {
        let clock = rig.clock
        return WiltedMacInboundRuntime(
            source: rig.source, transport: rig.scenario.mac.counted, directory: rig.directory,
            sleep: { _ in }, now: { clock.now })
    }

    private func phoneSends(_ rig: MediaRig, _ intents: [LibraryIntent]) async throws {
        let results = try await rig.scenario.phone.counted.send(intents: intents)
        XCTAssertEqual(Set(results.keys), Set(intents.map(\.id)), "every record has its own result")
        for (id, result) in results { XCTAssertNoThrow(try result.get(), id) }
    }

    private func requests(_ rig: MediaRig) throws -> [LibraryIntent] {
        try rig.entries.enumerated().map { index, entry in
            try .requestMedia(entryID: entry, deviceID: "phone", createdAt: rig.clock.now, id: "request-\(index + 1)")
        }
    }

    private func acks(_ rig: MediaRig) throws -> [LibraryIntent] {
        try rig.entries.enumerated().map { index, entry in
            try .mediaCached(entryID: entry, revisionID: try RevisionID(rawValue: "rev-1"), deviceID: "phone",
                             createdAt: rig.clock.now, id: "ack-\(index + 1)")
        }
    }

    /// One Mac round's read: the intents it is handed, as the poller would.
    private func macReads(_ rig: MediaRig, _ kind: String) async throws -> [LibraryIntent] {
        try await rig.scenario.mac.counted.poll([.intents]).intents.filter { intent in
            switch intent.action {
            case .mediaCached: kind == "ack"
            case .requestMedia: kind == "request"
            default: false
            }
        }.sorted { $0.id < $1.id }
    }

    /// Reconciles, then serves both requests, so each entry is held ready and waiting for its ack.
    private func serveRequests(_ rig: MediaRig, _ runtime: WiltedMacInboundRuntime) async throws {
        let reconciled = await runtime.service.reconcileAvailable()
        XCTAssertTrue(reconciled)
        try await phoneSends(rig, try requests(rig))
        let read = try await macReads(rig, "request")
        XCTAssertEqual(read.map(\.id), ["request-1", "request-2"])
        for intent in read { await runtime.consume(intent) }
        for entry in rig.entries {
            let held = await runtime.service.isHolding(entryID: entry, revisionID: try RevisionID(rawValue: "rev-1"))
            XCTAssertTrue(held, "\(entry.rawValue) is held until acknowledged")
        }
    }

    private func modified(_ url: URL) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    private func publishes(_ rig: MediaRig) -> Int { rig.scenario.mac.counted.snapshot["publishMedia"] }

    // MARK: - Accepted once

    func testPhoneMediaAcknowledgmentsAreAcceptedOnceAndAReplayedRoundMakesNoSecondAcceptance() async throws {
        let rig = try await mediaRig("media-ack-accepted-once")
        let runtime = mediaRuntime(rig)
        try await serveRequests(rig, runtime)
        try await phoneSends(rig, try acks(rig))
        let before = publishes(rig)

        let first = try await macReads(rig, "ack")
        XCTAssertEqual(first.map(\.id), ["ack-1", "ack-2"], "the Mac reads each acknowledgment record")
        for ack in first {
            let sweep = try await runtime.admit(ack)
            XCTAssertNotNil(sweep, "\(ack.id) is new")
            await sweep?.value
        }

        let accepted = await runtime.service.acceptedAcks
        XCTAssertEqual(accepted.map(\.intentID).sorted(), ["ack-1", "ack-2"], "each id accepted exactly once")
        for ack in first {
            let known = await runtime.ledger.contains(ack.id)
            XCTAssertTrue(known, "\(ack.id) is in the ledger after it was accepted")
        }
        XCTAssertEqual(publishes(rig) - before, 2, "one withdrawal per acknowledged entry")
        let bytes = try Data(contentsOf: rig.accountingURL)
        let stamp = try modified(rig.accountingURL)

        // The next round reads the same two records again: nothing is accepted, written or published.
        rig.clock.advance(30)
        let replay = try await macReads(rig, "ack")
        XCTAssertEqual(replay.map(\.id), ["ack-1", "ack-2"], "the records are still there")
        for ack in replay {
            let again = try await runtime.admit(ack)
            XCTAssertNil(again, "\(ack.id) is already recorded")
        }
        await runtime.service.drain()
        let acceptedAgain = await runtime.service.acceptedAcks
        XCTAssertEqual(acceptedAgain, accepted, "no second acceptance")
        XCTAssertEqual(try Data(contentsOf: rig.accountingURL), bytes, "no accounting write")
        XCTAssertEqual(try modified(rig.accountingURL), stamp, "the accounting file was not replaced")
        XCTAssertEqual(publishes(rig) - before, 2, "no second withdrawal")
    }

    /// A failed durable accept must not leave the id in the ledger: a ledger-first order would record
    /// the id, the next round would skip it, and the withdrawal would never happen.
    func testAFailedAcceptLeavesTheLedgerEmptyAndTheNextRoundAcceptsAndWithdraws() async throws {
        let rig = try await mediaRig("media-ack-accept-fails")
        let runtime = mediaRuntime(rig)
        try await serveRequests(rig, runtime)
        try await phoneSends(rig, [try acks(rig)[0]])
        let read = try await macReads(rig, "ack")
        let ack = try XCTUnwrap(read.first)
        let before = publishes(rig)

        // A directory where the accounting file belongs: the ledger beside it stays writable, the accept cannot save.
        let saved = try Data(contentsOf: rig.accountingURL)
        try FileManager.default.removeItem(at: rig.accountingURL)
        try FileManager.default.createDirectory(at: rig.accountingURL, withIntermediateDirectories: false)
        do {
            _ = try await runtime.admit(ack)
            XCTFail("a failed accounting write must fail the intent")
        } catch {}

        let known = await runtime.ledger.contains(ack.id)
        XCTAssertFalse(known, "the ledger records an id only after its acceptance is durable")
        let accepted = await runtime.service.acceptedAcks
        XCTAssertTrue(accepted.isEmpty)
        XCTAssertEqual(publishes(rig), before, "nothing was withdrawn")

        try FileManager.default.removeItem(at: rig.accountingURL)
        try saved.write(to: rig.accountingURL)
        let retry = try await runtime.admit(ack)
        await retry?.value
        let knownNow = await runtime.ledger.contains(ack.id)
        XCTAssertTrue(knownNow, "the next round accepts and records it")
        let acceptedNow = await runtime.service.acceptedAcks
        XCTAssertEqual(acceptedNow.map(\.intentID), [ack.id])
        XCTAssertEqual(publishes(rig) - before, 1, "exactly one withdrawal")
    }

    // MARK: - Withdrawn once, after reconcile

    func testAWithdrawalIsPublishedOnlyAfterTheLaunchReconcileAndThenExactlyOnce() async throws {
        let rig = try await mediaRig("media-ack-withdraw-after-reconcile")
        let first = mediaRuntime(rig)
        try await serveRequests(rig, first)
        try await phoneSends(rig, [try acks(rig)[0]])
        let read = try await macReads(rig, "ack")
        let ack = try XCTUnwrap(read.first)
        try await first.service.accept(ack)  // the process dies after the durable accept: no ledger, no sweep

        let restarted = mediaRuntime(rig)  // a new launch that has not reconciled yet
        let before = publishes(rig)
        let sweep = try await restarted.admit(ack)
        await sweep?.value
        await restarted.service.sweepExpired()
        XCTAssertEqual(publishes(rig), before, "no withdrawal before reconcileAvailable()")
        let knownEarly = await restarted.ledger.contains(ack.id)
        XCTAssertTrue(knownEarly, "the replayed ack is recorded; the accept had already happened")

        _ = await restarted.service.reconcileAvailable()
        await restarted.service.drain()
        let withdrawn = publishes(rig) - before
        XCTAssertGreaterThanOrEqual(withdrawn, 1)
        let entry = rig.entries[0]
        let held = await restarted.service.isHolding(entryID: entry, revisionID: try RevisionID(rawValue: "rev-1"))
        XCTAssertFalse(held)
        let offers = try await rig.scenario.phone.counted.mediaOffers()
        XCTAssertEqual(offers.first { $0.entryID == entry }?.state, .available, "a still-prepared entry returns to available")

        // Later rounds, and the same record read again, publish nothing more.
        let settled = publishes(rig)
        let replay = try await restarted.admit(ack)
        XCTAssertNil(replay)
        await restarted.service.scheduleSweep().value
        await restarted.service.drain()
        XCTAssertEqual(publishes(rig), settled, "exactly one withdrawal publish in total")
    }

    // MARK: - Account switch

    func testAnAccountSwitchBeforeTheWithdrawalPublishesNoMediaOffer() async throws {
        let rig = try await mediaRig("media-ack-account-switch")
        let runtime = mediaRuntime(rig)
        try await serveRequests(rig, runtime)
        try await phoneSends(rig, [try acks(rig)[0]])
        let read = try await macReads(rig, "ack")
        let ack = try XCTUnwrap(read.first)
        let offersBefore = await rig.scenario.allRecords(ofType: .offer)
        let driverBefore = rig.scenario.mac.driverLog.snapshot

        await rig.scenario.switchOwnerAction(for: rig.scenario.mac)()
        let sweep = try? await runtime.admit(ack)
        await sweep?.value
        await runtime.service.drain()

        let sent = rig.scenario.mac.driverLog.snapshot.since(driverBefore)[.sendChanges]
        XCTAssertEqual(sent, 0, "the Mac wrote nothing after the switch: \(rig.scenario.mac.driverLog.snapshot.since(driverBefore))")
        await rig.scenario.server.switchOwner(to: InMemoryCloudKitServer.defaultOwnerToken, notifyDrivers: false)
        let offersAfter = await rig.scenario.allRecords(ofType: .offer)
        XCTAssertEqual(offersAfter.map(\.recordChangeTag), offersBefore.map(\.recordChangeTag), "no offer was rewritten")
    }
}
