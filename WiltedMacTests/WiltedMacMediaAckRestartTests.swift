import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// Holds ready-audio uploads until released and counts what reaches the transport.
private final class HoldingMediaTransport: LibraryTransport, @unchecked Sendable {
    private let inner: InMemoryLibraryTransport
    private let lock = NSLock()
    private var holding = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var inFlight = 0
    private var peak = 0
    private var uploadCount = 0
    private var entered = 0
    private var offerPublishCount = 0

    init(_ inner: InMemoryLibraryTransport) { self.inner = inner }

    var readyUploads: Int { lock.withLock { uploadCount } }
    var uploadsStarted: Int { lock.withLock { entered } }
    var peakConcurrentUploads: Int { lock.withLock { peak } }
    /// Offers published without audio: `available` offers and withdrawals.
    var audiolessPublishes: Int { lock.withLock { offerPublishCount } }

    func holdUploads() { lock.withLock { holding = true } }
    func releaseUploads() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }

    func verifiedOwnerToken() async -> String? { await inner.verifiedOwnerToken() }
    func operationGeneration() async -> UInt64 { await inner.operationGeneration() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch { try await inner.fetchChanges(since: token) }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await inner.push(changes: changes) }
    func send(intent: LibraryIntent) async throws { try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws { try await inner.publish(record, as: channel) }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await inner.fetchDeviceRecords() }
    func mediaOffers() async throws -> [LibraryMediaOffer] { try await inner.mediaOffers() }
    func removeMedia(entryID: ItemID) async throws { try await inner.removeMedia(entryID: entryID) }
    func publishTranscript(_ transcript: LibraryTranscript) async throws { try await inner.publishTranscript(transcript) }
    func removeTranscript(entryID: ItemID) async throws { try await inner.removeTranscript(entryID: entryID) }
    func transcript(entryID: ItemID, revisionID: RevisionID) async throws -> LibraryTranscript? {
        try await inner.transcript(entryID: entryID, revisionID: revisionID)
    }

    func publishMedia(offer: LibraryMediaOffer, fileURL: URL) async throws {
        guard offer.state == .ready else {
            lock.withLock { offerPublishCount += 1 }
            return try await inner.publishMedia(offer: offer, fileURL: fileURL)
        }
        lock.withLock {
            entered += 1
            inFlight += 1
            peak = max(peak, inFlight)
        }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                guard holding else { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
        defer { lock.withLock { inFlight -= 1 } }
        try await inner.publishMedia(offer: offer, fileURL: fileURL)
        lock.withLock { uploadCount += 1 }
    }
}

/// A `mediaCached` acknowledgment is accepted durably before the ledger records it, and a
/// withdrawal comes only from persisted accounting after a completed reconcile.
@MainActor
final class WiltedMacMediaAckRestartTests: XCTestCase {
    private let macID = "mac-test"
    private let phoneID = "iphone-a"
    private let tabletID = "ipad-b"

    private struct Rig {
        let server: InMemoryLibraryServer
        let mac: InMemoryLibraryTransport
        let phone: InMemoryLibraryTransport
        let source: ScriptedAudioSource
        let clock: MutableClock
        let directory: URL
        var accountingURL: URL { directory.appendingPathComponent("media-accounting.json") }
    }

    private func rig(_ name: String) -> Rig {
        let server = InMemoryLibraryServer(writerDeviceID: macID)
        return Rig(
            server: server, mac: InMemoryLibraryTransport(deviceID: macID, server: server),
            phone: InMemoryLibraryTransport(deviceID: phoneID, server: server), source: ScriptedAudioSource(),
            clock: MutableClock(Date(timeIntervalSince1970: 1_800_000_000)), directory: wiltedTemporaryDirectory(name)
        )
    }

    /// One prepared, queued entry the Mac offers.
    private func queuedEntry(_ rig: Rig, _ name: String) throws -> (ItemID, WiltedMacReadyAudio) {
        let entry = try ItemID(rawValue: name)
        let file = rig.directory.appendingPathComponent("\(name)-rev-1.m4a")
        try Data(repeating: 7, count: 4_096).write(to: file)
        let audio = WiltedMacReadyAudio(
            revisionID: try RevisionID(rawValue: "rev-1"), contentHash: try MediaHash.sha256(fileAt: file),
            byteCount: 4_096, mediaType: "audio/mp4", durationSeconds: 60, fileURL: file,
            preparation: LibraryMediaPreparation(preparedAt: Timestamp(rig.clock.now))
        )
        rig.source.set(entry, audio)
        rig.source.setQueued(entry, true)
        return (entry, audio)
    }

    private func service(_ rig: Rig, transport: (any LibraryTransport)? = nil,
                         write: WiltedMacMediaService.AccountingWriter? = nil) -> WiltedMacMediaService {
        let clock = rig.clock
        return WiltedMacMediaService(
            source: rig.source, transport: transport ?? rig.mac, accountingURL: rig.accountingURL,
            now: { clock.now }, sleep: { _ in },
            accountingWrite: write ?? { try DurableFile.replace($0, to: $1) })
    }

    private func runtime(_ rig: Rig, transport: (any LibraryTransport)? = nil) -> WiltedMacInboundRuntime {
        let clock = rig.clock
        return WiltedMacInboundRuntime(
            source: rig.source, transport: transport ?? rig.mac, directory: rig.directory,
            sleep: { _ in }, now: { clock.now })
    }

    private func request(_ rig: Rig, _ entry: ItemID, from device: String, _ id: String) throws -> LibraryIntent {
        try LibraryIntent.requestMedia(entryID: entry, deviceID: device, createdAt: rig.clock.now, id: id)
    }

    private func cached(_ rig: Rig, _ entry: ItemID, from device: String, _ id: String, at created: Date? = nil) throws -> LibraryIntent {
        try LibraryIntent.mediaCached(
            entryID: entry, revisionID: try RevisionID(rawValue: "rev-1"), deviceID: device,
            createdAt: created ?? rig.clock.now, id: id)
    }

    private func offerState(_ rig: Rig) async throws -> LibraryMediaOffer.State? {
        try await rig.phone.mediaOffers().first?.state
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for \(what)")
    }

    private func storedJSON(_ rig: Rig) throws -> [String: Any] {
        let data = try Data(contentsOf: rig.accountingURL)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Crash windows

    func testCrashAfterAcceptBeforeLedgerIsReplayedAndWithdrawsOnce() async throws {
        let rig = rig("ack-crash-before-ledger")
        let (entry, audio) = try queuedEntry(rig, "episode-crash-accept")
        let first = runtime(rig)
        _ = await first.service.reconcileAvailable()
        await first.consume(try request(rig, entry, from: phoneID, "r-1"))
        let ack = try cached(rig, entry, from: phoneID, "ack-1")

        try await first.service.accept(ack)  // the process dies here: no ledger write, no sweep
        let held = await first.service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(held, "accepting an ack withdraws nothing by itself")

        let restarted = runtime(rig)
        let knownBefore = await restarted.ledger.contains("ack-1")
        XCTAssertFalse(knownBefore)
        _ = await restarted.service.reconcileAvailable()
        await restarted.consume(ack)

        let knownAfter = await restarted.ledger.contains("ack-1")
        XCTAssertTrue(knownAfter, "the replayed ack is recorded after it was already accepted")
        let stillHeld = await restarted.service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(stillHeld)
        let state = try await offerState(rig)
        XCTAssertEqual(state, .available, "a still-prepared entry returns to available, never notReady")
    }

    func testAcceptWriteFailureLeavesNoLedgerNoWithdrawalAndRetriesNextRound() async throws {
        let rig = rig("ack-write-failure")
        let (entry, audio) = try queuedEntry(rig, "episode-write-failure")
        let runtime = runtime(rig)
        _ = await runtime.service.reconcileAvailable()
        await runtime.consume(try request(rig, entry, from: phoneID, "r-1"))
        let sink = WiltedMacLibraryIntentSink(consumer: { intent in _ = try await runtime.admit(intent) })
        let ack = try cached(rig, entry, from: phoneID, "ack-1")
        let before = try Data(contentsOf: rig.accountingURL)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.directory.path) }
        do {
            try await sink.receive(ack)
            XCTFail("a failed accounting write must fail the intent")
        } catch {}

        let known = await runtime.ledger.contains("ack-1")
        XCTAssertFalse(known, "no ledger write without a durable accept")
        let held = await runtime.service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(held)
        let state = try await offerState(rig)
        XCTAssertEqual(state, .ready, "nothing is withdrawn")
        XCTAssertEqual(try Data(contentsOf: rig.accountingURL), before)
        let recorded = await sink.recorded
        XCTAssertTrue(recorded.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.directory.path)
        try await sink.receive(ack)  // the next round hands the same intent over again, same process
        await runtime.service.drain()
        let knownNow = await runtime.ledger.contains("ack-1")
        XCTAssertTrue(knownNow)
        let after = try await offerState(rig)
        XCTAssertEqual(after, .available)
    }

    func testAcceptWithUncertainFolderSyncThrowsSoNoLedgerWriteFollowsAndRollsBack() async throws {
        let rig = rig("ack-uncertain-sync")
        let (entry, audio) = try queuedEntry(rig, "episode-uncertain-accept")
        let uncertain = FailureSwitch()
        let service = service(rig, write: { data, url in
            let result = try DurableFile.replace(data, to: url)
            return uncertain.isOn ? .replacedDirectorySyncUncertain(DurableFile.ReplacementFailure(code: EIO)) : result
        })
        _ = await service.reconcileAvailable()
        await service.handle(try request(rig, entry, from: phoneID, "r-1"))
        let ack = try cached(rig, entry, from: phoneID, "ack-1")

        uncertain.isOn = true
        do {
            try await service.accept(ack)  // `admit` writes the ledger only after this returns
            XCTFail("an accept whose accounting is not confirmed durable must throw")
        } catch {}

        let acks = await service.acceptedAcks
        XCTAssertTrue(acks.isEmpty, "memory is rolled back")
        let delivered = await service.delivered
        XCTAssertNil(delivered[entry.rawValue])
        let held = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(held)

        uncertain.isOn = false  // the next round hands the intent over again
        try await service.accept(ack)
        let acksNow = await service.acceptedAcks
        XCTAssertEqual(acksNow.count, 1)
    }

    func testBookingPersistFailureLeavesNoUnsavedBooksForASweepToWithdraw() async throws {
        let rig = rig("ack-booking-persist-fails")
        let (entry, audio) = try queuedEntry(rig, "episode-booking-fails")
        let transport = HoldingMediaTransport(rig.mac)
        let failing = FailureSwitch()
        let service = service(rig, transport: transport, write: { data, url in
            if failing.isOn { throw POSIXError(.ENOSPC) }
            return try DurableFile.replace(data, to: url)
        })
        _ = await service.reconcileAvailable()
        transport.holdUploads()
        let served = await service.enqueue(try request(rig, entry, from: phoneID, "r-1"))
        try await eventually("the upload to start") { transport.uploadsStarted == 1 }
        rig.clock.advance(5)
        try await service.accept(try cached(rig, entry, from: phoneID, "ack-1"))
        let publishesBefore = transport.audiolessPublishes

        failing.isOn = true  // the booking save fails after the audio reached the transport
        transport.releaseUploads()
        await served.value
        await service.scheduleSweep().value

        XCTAssertEqual(transport.audiolessPublishes, publishesBefore, "the sweep withdraws nothing from unsaved books")
        let held = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(held, "the failed booking is rolled back")
    }

    private func uncertainWriter(_ uncertain: FailureSwitch) -> WiltedMacMediaService.AccountingWriter {
        { data, url in
            let result = try DurableFile.replace(data, to: url)
            return uncertain.isOn ? .replacedDirectorySyncUncertain(DurableFile.ReplacementFailure(code: EIO)) : result
        }
    }

    /// The same steps `WiltedMacInboundRuntime.admit` runs for a `mediaCached` intent.
    private func admitAck(_ service: WiltedMacMediaService, _ ledger: WiltedMacIntentLedger,
                          _ ack: LibraryIntent) async throws -> Bool {
        if await ledger.contains(ack.id) { return false }
        try await service.accept(ack)
        return try await ledger.recordIfNew(ack.id)
    }

    func testReplayOfAnUncertainAcceptAfterRestartIsNotLedgeredUntilDurable() async throws {
        let rig = rig("ack-uncertain-then-restart")
        let (entry, _) = try queuedEntry(rig, "episode-uncertain-restart")
        let uncertain = FailureSwitch()
        let first = service(rig, write: uncertainWriter(uncertain))
        _ = await first.reconcileAvailable()
        await first.handle(try request(rig, entry, from: phoneID, "r-1"))
        let ack = try cached(rig, entry, from: phoneID, "ack-1")
        uncertain.isOn = true
        do { try await first.accept(ack); XCTFail("uncertain accept must throw") } catch {}
        // The replacement file landed. The process restarts (no system crash) and loads it.
        let ledger = WiltedMacIntentLedger(fileURL: rig.directory.appendingPathComponent("intent-ledger.json"), now: { rig.clock.now })
        let restarted = service(rig, write: uncertainWriter(uncertain))
        let loaded = await restarted.acceptedAcks
        XCTAssertEqual(loaded.count, 1, "the landed file is loaded")

        do { _ = try await admitAck(restarted, ledger, ack); XCTFail("a replay must not succeed while durability is unconfirmed") } catch {}
        let knownWhileUncertain = await ledger.contains("ack-1")
        XCTAssertFalse(knownWhileUncertain, "no ledger entry while the accounting is unconfirmed")

        uncertain.isOn = false
        let recorded = try await admitAck(restarted, ledger, ack)
        XCTAssertTrue(recorded)
        let again = try await admitAck(restarted, ledger, ack)
        XCTAssertFalse(again, "ledgered once")
    }

    /// An offer booked with an uncertain save, then due for withdrawal (expired).
    private func bookedUncertainly(_ rig: Rig, _ name: String, existing: Bool, transport: HoldingMediaTransport,
                                   uncertain: FailureSwitch) async throws -> (WiltedMacMediaService, ItemID) {
        let (entry, _) = try queuedEntry(rig, name)
        let service = service(rig, transport: transport, write: uncertainWriter(uncertain))
        _ = await service.reconcileAvailable()
        if existing {
            await service.handle(try request(rig, entry, from: phoneID, "r-1"))
            uncertain.isOn = true
            await service.handle(try request(rig, entry, from: tabletID, "r-2"))  // adds a requester
        } else {
            uncertain.isOn = true
            await service.handle(try request(rig, entry, from: phoneID, "r-1"))  // books anew
        }
        rig.clock.advance(WiltedMacMediaService.timeToLive + 60)
        return (service, entry)
    }

    func testSweepWithdrawsNothingAfterAnUncertainNewBookingUntilConfirmed() async throws {
        let rig = rig("sweep-uncertain-new-booking")
        let transport = HoldingMediaTransport(rig.mac)
        let uncertain = FailureSwitch()
        let (service, entry) = try await bookedUncertainly(rig, "episode-new-booking", existing: false, transport: transport, uncertain: uncertain)
        let before = transport.audiolessPublishes
        await service.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, before, "no withdrawal on unconfirmed accounting")
        let held = await service.isHolding(entryID: entry, revisionID: try RevisionID(rawValue: "rev-1"))
        XCTAssertTrue(held)
        uncertain.isOn = false
        await service.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, before + 1, "one withdrawal once the save is confirmed")
        await service.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, before + 1)
    }

    func testSweepWithdrawsNothingAfterAnUncertainRequesterAddedToAnExistingBooking() async throws {
        let rig = rig("sweep-uncertain-added-requester")
        let transport = HoldingMediaTransport(rig.mac)
        let uncertain = FailureSwitch()
        let (service, _) = try await bookedUncertainly(rig, "episode-added-requester", existing: true, transport: transport, uncertain: uncertain)
        let before = transport.audiolessPublishes
        await service.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, before)
        uncertain.isOn = false
        await service.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, before + 1)
        await service.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, before + 1)
    }

    func testRestartedServiceWithUnconfirmedLoadedAccountingWithdrawsNothingUntilConfirmed() async throws {
        let rig = rig("sweep-uncertain-restart")
        let transport = HoldingMediaTransport(rig.mac)
        let uncertain = FailureSwitch()
        let (_, _) = try await bookedUncertainly(rig, "episode-restart-sweep", existing: true, transport: transport, uncertain: uncertain)
        let restarted = service(rig, transport: transport, write: uncertainWriter(uncertain))
        _ = await restarted.reconcileAvailable()
        let before = transport.audiolessPublishes
        await restarted.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, before, "loaded accounting is unconfirmed while the writer is uncertain")
        uncertain.isOn = false
        await restarted.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, before + 1)
    }

    func testTwoRequestersWithACrashBetweenAcksWithdrawOnlyAfterBoth() async throws {
        let rig = rig("ack-two-requesters")
        let (entry, audio) = try queuedEntry(rig, "episode-two-acks")
        let first = runtime(rig)
        _ = await first.service.reconcileAvailable()
        await first.consume(try request(rig, entry, from: phoneID, "r-1"))
        await first.consume(try request(rig, entry, from: tabletID, "r-2"))
        await first.consume(try cached(rig, entry, from: phoneID, "ack-a"))

        let restarted = runtime(rig)  // crash between the two acks
        _ = await restarted.service.reconcileAvailable()
        await restarted.service.drain()
        let afterOne = await restarted.service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(afterOne, "the first ack survived the restart and is not enough")

        await restarted.consume(try cached(rig, entry, from: tabletID, "ack-b"))
        let afterBoth = await restarted.service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(afterBoth)
    }

    func testReuploadThenReplayedOldAckDoesNotCompleteTheNewUpload() async throws {
        let rig = rig("ack-replay-after-reupload")
        let (entry, audio) = try queuedEntry(rig, "episode-replay")
        let service = service(rig)
        _ = await service.reconcileAvailable()
        await service.handle(try request(rig, entry, from: phoneID, "r-1"))
        let old = try cached(rig, entry, from: phoneID, "ack-old")
        try await service.deliver(old)
        let withdrawn = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(withdrawn)

        rig.clock.advance(60)
        await service.handle(try request(rig, entry, from: phoneID, "r-2"))
        let reuploaded = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(reuploaded)

        rig.clock.advance(60)
        try await service.deliver(old)  // the same ack id arrives again
        let held = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(held, "a replayed ack id never completes a later upload")
    }

    func testAckOlderThanSevenDaysIsIgnoredWithoutAWrite() async throws {
        let rig = rig("ack-too-old")
        let (entry, audio) = try queuedEntry(rig, "episode-old-ack")
        let service = service(rig)
        _ = await service.reconcileAvailable()
        await service.handle(try request(rig, entry, from: phoneID, "r-1"))
        let before = try Data(contentsOf: rig.accountingURL)

        let stale = try cached(
            rig, entry, from: phoneID, "ack-stale",
            at: rig.clock.now.addingTimeInterval(-WiltedMacMediaService.maximumIntentAge - 30))
        try await service.accept(stale)

        let held = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(held)
        XCTAssertEqual(try Data(contentsOf: rig.accountingURL), before, "an ignored ack writes nothing")
        let delivered = await service.delivered
        XCTAssertNil(delivered[entry.rawValue])
    }

    func testCrashAfterWithdrawalPublishRepeatsOneWithdrawalAndNoMore() async throws {
        let rig = rig("ack-crash-after-withdrawal")
        let (entry, audio) = try queuedEntry(rig, "episode-withdraw-crash")
        let transport = HoldingMediaTransport(rig.mac)
        let failing = FailureSwitch()
        let first = service(rig, transport: transport, write: { data, url in
            if failing.isOn { throw POSIXError(.ENOSPC) }
            return try DurableFile.replace(data, to: url)
        })
        _ = await first.reconcileAvailable()
        await first.handle(try request(rig, entry, from: phoneID, "r-1"))
        try await first.accept(try cached(rig, entry, from: phoneID, "ack-1"))
        let beforeWithdrawal = transport.audiolessPublishes

        failing.isOn = true  // the withdrawal reaches iCloud, then the process dies before saving
        await first.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, beforeWithdrawal + 1)

        let restarted = service(rig, transport: transport)
        _ = await restarted.reconcileAvailable()
        await restarted.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, beforeWithdrawal + 2, "the repeat is one publish for that revision")
        let held = await restarted.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(held)

        _ = await restarted.reconcileAvailable()
        await restarted.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, beforeWithdrawal + 2, "nothing more is published")
    }

    func testSweepBeforeTheFirstCompletedReconcileWithdrawsNothing() async throws {
        let rig = rig("ack-sweep-before-reconcile")
        let (entry, audio) = try queuedEntry(rig, "episode-sweep-early")
        let first = service(rig)
        _ = await first.reconcileAvailable()
        await first.handle(try request(rig, entry, from: phoneID, "r-1"))
        try await first.accept(try cached(rig, entry, from: phoneID, "ack-1"))  // complete, not yet withdrawn

        let transport = HoldingMediaTransport(rig.mac)
        let restarted = service(rig, transport: transport)
        await restarted.sweepExpired()
        await restarted.scheduleSweep().value
        XCTAssertEqual(transport.audiolessPublishes, 0, "no withdrawal before a reconcile completes")
        let stateEarly = try await offerState(rig)
        XCTAssertEqual(stateEarly, .ready)
        let heldEarly = await restarted.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(heldEarly)

        _ = await restarted.reconcileAvailable()
        await restarted.drain()
        let stateAfter = try await offerState(rig)
        XCTAssertEqual(stateAfter, .available, "the sweep the reconcile queued withdraws, and a prepared entry stays available")
        let heldAfter = await restarted.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(heldAfter)
    }

    // MARK: Upload lane

    func testAckAcceptedWhileAnUploadIsHeldIsDurableThenAppliedWhenItBooks() async throws {
        let rig = rig("ack-during-upload")
        let (entry, audio) = try queuedEntry(rig, "episode-held-upload")
        let transport = HoldingMediaTransport(rig.mac)
        let service = service(rig, transport: transport)
        _ = await service.reconcileAvailable()
        transport.holdUploads()
        let served = await service.enqueue(try request(rig, entry, from: phoneID, "r-1"))
        try await eventually("the upload to start") { transport.uploadsStarted == 1 }

        rig.clock.advance(5)
        try await service.accept(try cached(rig, entry, from: phoneID, "ack-1"))
        let stored = try storedJSON(rig)
        XCTAssertEqual((stored["acceptedAcks"] as? [Any])?.count, 1, "durable before the upload is released")
        XCTAssertEqual((stored["delivered"] as? [String: String])?[entry.rawValue], "rev-1")
        XCTAssertEqual(transport.readyUploads, 0)

        transport.releaseUploads()
        await served.value
        await service.scheduleSweep().value
        let held = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(held, "the ack applied when the upload booked, so the sweep withdrew it")
    }

    func testTwoQueuedRequestsForOneEntryUploadOnceAndOneAtATime() async throws {
        let rig = rig("ack-queued-once")
        let (entry, _) = try queuedEntry(rig, "episode-two-queued")
        let transport = HoldingMediaTransport(rig.mac)
        let service = service(rig, transport: transport)
        _ = await service.reconcileAvailable()
        transport.holdUploads()
        let first = await service.enqueue(try request(rig, entry, from: phoneID, "r-1"))
        let second = await service.enqueue(try request(rig, entry, from: tabletID, "r-2"))
        try await eventually("the first upload to start") { transport.uploadsStarted >= 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.uploadsStarted, 1, "the second request waits behind the first")

        transport.releaseUploads()
        await first.value
        await second.value
        XCTAssertEqual(transport.readyUploads, 1)
        XCTAssertEqual(transport.peakConcurrentUploads, 1)
    }

    func testSweepAndReconcileFiredDuringAHeldUploadRunOnlyAfterItBooks() async throws {
        let rig = rig("ack-sweep-reconcile-held")
        let (entry, audio) = try queuedEntry(rig, "episode-held-lane")
        let transport = HoldingMediaTransport(rig.mac)
        let service = service(rig, transport: transport)
        _ = await service.reconcileAvailable()
        transport.holdUploads()
        let served = await service.enqueue(try request(rig, entry, from: phoneID, "r-1"))
        try await eventually("the upload to start") { transport.uploadsStarted == 1 }
        rig.clock.advance(5)
        try await service.accept(try cached(rig, entry, from: phoneID, "ack-1"))
        let publishesBefore = transport.audiolessPublishes

        let sweep = await service.scheduleSweep()
        let reconcile = Task { await service.reconcileAvailable() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(transport.audiolessPublishes, publishesBefore, "neither runs while the upload is held")
        let heldWhileUploading = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(heldWhileUploading, "nothing is booked yet")

        transport.releaseUploads()
        await served.value
        await sweep.value
        _ = await reconcile.value
        let held = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertFalse(held, "after the booking the sweep withdrew the acknowledged asset")
        XCTAssertEqual(transport.readyUploads, 1)
    }

    func testOldAcceptedAckIsNotAppliedToALaterReupload() async throws {
        let rig = rig("ack-old-not-applied")
        let (entry, audio) = try queuedEntry(rig, "episode-old-accepted")
        let service = service(rig)
        _ = await service.reconcileAvailable()
        try await service.deliver(try cached(rig, entry, from: phoneID, "ack-early"))  // before any upload

        rig.clock.advance(60)
        await service.handle(try request(rig, entry, from: phoneID, "r-1"))
        await service.scheduleSweep().value
        let held = await service.isHolding(entryID: entry, revisionID: audio.revisionID)
        XCTAssertTrue(held, "an ack accepted before the upload started belongs to an earlier copy")
    }

    // MARK: File format

    func testAccountingFileFromBeforeAcceptedAcksLoadsUnchanged() async throws {
        let rig = rig("ack-old-format")
        let old = """
        {"delivered":{"episode-a":"rev-1"},"published":{"episode-a":"rev-1"},"records":[{"acked":[],"key":{"entryID":"episode-a","revisionID":"rev-1"},"requesters":["iphone-a"],"touchedAt":776000000}],"transcripts":{},"version":1}
        """
        try Data(old.utf8).write(to: rig.accountingURL)
        let service = service(rig)

        let count = await service.accountedAssetCount
        XCTAssertEqual(count, 1)
        let delivered = await service.delivered
        XCTAssertEqual(delivered, ["episode-a": "rev-1"])
        let held = await service.isHolding(entryID: try ItemID(rawValue: "episode-a"), revisionID: try RevisionID(rawValue: "rev-1"))
        XCTAssertTrue(held)
        let acks = await service.acceptedAcks
        XCTAssertTrue(acks.isEmpty)
        XCTAssertEqual(try Data(contentsOf: rig.accountingURL), Data(old.utf8), "loading writes nothing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.accountingURL.appendingPathExtension("corrupt").path))
    }
}

private final class FailureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue } }
    }
}
