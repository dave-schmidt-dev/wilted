import CloudKit
import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// The Mac's single phone wake record: one raw save at most every 20 minutes, and only after a
/// write of something the phone fetches.
final class PhoneWakeTests: XCTestCase {
    private let mapper = LibraryRecordMapper()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func wakeSaves(_ server: FakeMediaServer) async -> Int {
        let name = "raw save \(mapper.phoneWakeRecordID.recordName)"
        return await server.log.filter { $0 == name }.count
    }

    private func wakeRecords(_ server: FakeMediaServer) async -> [CKRecord] {
        await server.allRecords().filter { $0.recordType == PhoneWakeNames.recordType }
    }

    private func entryChange(_ index: Int) throws -> PendingLibraryChange {
        PendingLibraryChange(localSeq: UInt64(index + 1), change: .entry(try makeEntry("ep-\(index)")), baseVersion: 0)
    }

    private func projection(revision: Int64) throws -> LibraryHeadlineProjection {
        try LibraryHeadlineProjection(revision: revision, updatedAt: start, recent: [], saved: [], publishers: [])
    }

    func testPhoneWakeRecordShapeAndWakesPhoneMapping() throws {
        XCTAssertEqual(PhoneWakeNames.recordType, "PhoneWakeRecord")
        XCTAssertTrue(PhoneWakeNames.filterEnabled)
        XCTAssertEqual(PhoneWakeNames.subscriptionID, "wilted.phone-wake.v1")
        XCTAssertEqual(LibraryRecordType(rawValue: PhoneWakeNames.recordType), .phoneWake)
        XCTAssertEqual(mapper.phoneWakeRecordID.recordName, "wake:phone")
        XCTAssertEqual(mapper.phoneWakeRecordID.zoneID, mapper.zoneID)

        let record = try mapper.record(phoneWakeAt: start)
        XCTAssertEqual(record.recordType, PhoneWakeNames.recordType)
        XCTAssertEqual(try mapper.phoneWakeSentAt(from: record), start)
        XCTAssertEqual(try mapper.decode(record), .skipped(recordType: PhoneWakeNames.recordType))

        let waking: Set<LibraryRecordType> = [
            .entry, .source, .slot, .notebookEntry, .offer, .offerIndex,
            .outcome, .outcomeIndex, .publication, .deviceLink,
        ]
        for type in LibraryRecordType.allCases {
            XCTAssertEqual(type.wakesPhone, waking.contains(type), "\(type)")
        }
    }

    func testPlayingCheckpointsBulletinsAndHeadlinesAfterLaunchWakeSaveNoWake() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        try await mac.transport.sendPhoneWakeIfDue(now: start)
        let launch = await wakeSaves(fixture.server)
        XCTAssertEqual(launch, 1, "the launch wake is sent")
        let launchSummary = await mac.transport.operationSummary()
        XCTAssertGreaterThanOrEqual(launchSummary.count(for: .phoneWake), 2, "the read and save use their own caller")

        let bulletins = try LibraryBulletins(alertsEnabled: true, headlinesEnabled: false, headlines: [], updatedAt: start)
        for round in 1...120 {
            let now = start.addingTimeInterval(TimeInterval(round) * 30)
            try await mac.transport.publish(makePosition(device: "mac", entry: "ep-\(round % 4)"), as: .nowPlaying)
            if round % 30 == 0 {
                try await mac.transport.publishBulletins(bulletins)
                try await mac.transport.publishHeadlineProjection(try projection(revision: Int64(round / 30)))
            }
            try await mac.transport.sendPhoneWakeIfDue(now: now)
        }

        let total = await wakeSaves(fixture.server)
        XCTAssertEqual(total, launch, "playing, bulletin and headline writes never wake the phone")
    }

    func testAnHourOfEntryChangesSavesAtMostThreeWakes() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        let baseline = await wakeSaves(fixture.server)
        for round in 0..<120 {
            let now = start.addingTimeInterval(TimeInterval(round) * 30)
            let result = try await mac.transport.push(changes: [try entryChange(round)])
            XCTAssertEqual(result.acknowledged.count, 1)
            try await mac.transport.sendPhoneWakeIfDue(now: now)
        }
        let saves = await wakeSaves(fixture.server) - baseline
        XCTAssertLessThanOrEqual(saves, 3, "at most one wake per 20 minutes")
        XCTAssertGreaterThanOrEqual(saves, 2)
    }

    func testAChangeFiveMinutesAfterAWakeWaitsForTwentyMinutesThenSavesOnce() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        try await mac.transport.sendPhoneWakeIfDue(now: start)
        let launch = await wakeSaves(fixture.server)
        XCTAssertEqual(launch, 1)

        let pushed = try await mac.transport.push(changes: [try entryChange(0)])
        XCTAssertEqual(pushed.acknowledged.count, 1)
        try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(300))
        try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(1199))
        let early = await wakeSaves(fixture.server)
        XCTAssertEqual(early, launch, "no wake before the spacing passes")

        try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(1200))
        let due = await wakeSaves(fixture.server)
        XCTAssertEqual(due, launch + 1, "exactly one wake at 20 minutes")

        try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(1201))
        let after = await wakeSaves(fixture.server)
        XCTAssertEqual(after, launch + 1, "the pending wake is cleared after it is sent")
    }

    func testANewTransportHonorsAWakeRecordFiveMinutesOld() async throws {
        let fixture = try MediaFixture()
        let old = start.addingTimeInterval(-300)
        _ = await fixture.server.putRaw(try mapper.record(phoneWakeAt: old))
        let baseline = await wakeSaves(fixture.server)
        let mac = try fixture.endpoint("mac", writer: true)

        try await mac.transport.sendPhoneWakeIfDue(now: start)
        var saves = await wakeSaves(fixture.server)
        XCTAssertEqual(saves, baseline, "five minutes after a wake, none is due")

        for round in 1..<30 {
            try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(TimeInterval(round) * 30))
        }
        saves = await wakeSaves(fixture.server)
        XCTAssertEqual(saves, baseline, "no wake before the spacing after the server copy")

        try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(900))
        saves = await wakeSaves(fixture.server)
        XCTAssertEqual(saves, baseline + 1, "exactly one wake when the spacing has passed")

        for offset in [930.0, 1800, 3600, 7200] as [TimeInterval] {
            try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(offset))
        }
        saves = await wakeSaves(fixture.server)
        XCTAssertEqual(saves, baseline + 1, "no further wake with no new change")

        let asked = await mac.driver.askedNames
        let wakeName = mapper.phoneWakeRecordID.recordName
        XCTAssertEqual(asked.filter { $0.contains(wakeName) }.count, 1, "the wake record is read once")
    }

    func testARawDeviceLinkDeleteMarksAWakeForTheNextDueTime() async throws {
        let fixture = try MediaFixture()
        let mac = try fixture.endpoint("mac", writer: true)
        try await mac.transport.publishDeviceLink(LibraryDeviceLink(deviceID: "phone", linkedAt: start))
        try await mac.transport.sendPhoneWakeIfDue(now: start)
        let launch = await wakeSaves(fixture.server)
        XCTAssertEqual(launch, 1)

        try await mac.transport.deleteDeviceLink(deviceID: "phone")
        let afterDelete = await wakeSaves(fixture.server)
        XCTAssertEqual(afterDelete, launch, "the raw delete itself saves no wake")

        try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(300))
        let early = await wakeSaves(fixture.server)
        XCTAssertEqual(early, launch)

        try await mac.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(1200))
        let due = await wakeSaves(fixture.server)
        XCTAssertEqual(due, launch + 1, "one wake at the next due time")
    }

    func testANonWriterTransportSavesNoWakeAfterAnySend() async throws {
        let fixture = try MediaFixture()
        let phone = try fixture.endpoint("phone", writer: false)
        try await phone.transport.publish(makePosition(device: "phone", entry: "ep-1"), as: .nowPlaying)
        try await phone.transport.publish(makePosition(device: "phone", entry: "ep-1"), as: .progress)
        try await phone.transport.announceDevice(
            LibraryDeviceAnnouncement(deviceID: "phone", kind: "iPhone", announcedAt: start))
        let intent = try LibraryIntent.requestMedia(
            entryID: item("ep-1"), deviceID: "phone", createdAt: start, id: "i-1")
        try await phone.transport.send(intent: intent)

        for offset in [0.0, 1200, 3600] as [TimeInterval] {
            try await phone.transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(offset))
        }
        let saves = await wakeSaves(fixture.server)
        let records = await wakeRecords(fixture.server)
        XCTAssertEqual(saves, 0)
        XCTAssertTrue(records.isEmpty)
    }

    func testAHangingWakeSaveDoesNotBlockAPlayingCheckpointAndLeavesTheWakePending() async throws {
        let fixture = try MediaFixture()
        let outbox = CloudKitLibraryOutbox()
        let inner = FakeMediaDriver(server: fixture.server, outbox: outbox)
        let driver = HangingWakeSaveDriver(inner: inner, hangingRecordType: PhoneWakeNames.recordType)
        let server = fixture.server
        let transport = try CloudKitLibraryTransport(
            deviceID: "mac", isLibraryWriter: true, driver: driver,
            driverFactory: { _ in driver }, outbox: outbox)
        await transport.setPhoneWakeTimeout(0.05)

        let firstRound = start
        let wakeTask = Task { try await transport.sendPhoneWakeIfDue(now: firstRound) }
        await driver.waitUntilSaveEntered()

        let clock = ContinuousClock()
        let began = clock.now
        try await transport.publish(makePosition(device: "mac", entry: "ep-1"), as: .nowPlaying)
        let elapsed = clock.now - began
        XCTAssertLessThan(elapsed, .seconds(1), "a playing checkpoint never queues behind the wake save")

        switch await wakeTask.result {
        case .success: XCTFail("a wake save that never returns must time out")
        case .failure: break
        }
        let savesAfterTimeout = await wakeSaves(server)
        let recordsAfterTimeout = await wakeRecords(server)
        XCTAssertEqual(savesAfterTimeout, 0)
        XCTAssertTrue(recordsAfterTimeout.isEmpty)

        await driver.stopHangingAndRelease()
        try await transport.sendPhoneWakeIfDue(now: start.addingTimeInterval(1))
        let savesAfterRetry = await wakeSaves(server)
        let records = await wakeRecords(server)
        XCTAssertEqual(savesAfterRetry, 1, "an abandoned save leaves the wake pending")
        XCTAssertEqual(records.count, 1)
    }
}

/// A driver whose raw save of the wake record never returns until released, while everything else
/// delegates to a fake engine.
private actor HangingWakeSaveDriver: CloudKitEngineDriver {
    private let inner: FakeMediaDriver
    private let hangingRecordType: String
    private var hanging = true
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(inner: FakeMediaDriver, hangingRecordType: String) {
        self.inner = inner
        self.hangingRecordType = hangingRecordType
    }

    var events: AsyncStream<CloudKitEngineEvent> { get async { await inner.events } }
    nonisolated var supportsAtomicSend: Bool { true }
    nonisolated func isValidStateData(_ data: Data) -> Bool { true }

    func waitUntilSaveEntered() async {
        if entered { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            enteredWaiters.append(continuation)
        }
    }

    func stopHangingAndRelease() {
        hanging = false
        let waiters = releaseWaiters
        releaseWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func currentAccountIdentity() async throws -> CloudKitAccountIdentity? {
        try await inner.currentAccountIdentity()
    }

    func ensureZone() async throws { try await inner.ensureZone() }
    func ensureZone(_ zoneID: CKRecordZone.ID) async throws { try await inner.ensureZone(zoneID) }
    func fetchChanges() async throws { try await inner.fetchChanges() }
    func fetchChanges(zoneIDs: Set<CKRecordZone.ID>) async throws { try await inner.fetchChanges(zoneIDs: zoneIDs) }
    func fetchRecords(_ ids: [CKRecord.ID]) async throws -> [CKRecord] { try await inner.fetchRecords(ids) }
    func fetchRecordsIfPresent(_ ids: [CKRecord.ID], desiredKeys: [CKRecord.FieldKey]?) async throws -> [CKRecord] {
        try await inner.fetchRecordsIfPresent(ids, desiredKeys: desiredKeys)
    }

    func saveRecordRaw(_ record: CKRecord, progress: @escaping @Sendable (Double) -> Void) async throws {
        if record.recordType == hangingRecordType, hanging {
            if !entered {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters = []
                for waiter in waiters { waiter.resume() }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                releaseWaiters.append(continuation)
            }
            return
        }
        try await inner.saveRecordRaw(record, progress: progress)
    }

    func fetchAssetRecordRaw(_ id: CKRecord.ID, assetField: String, to destination: URL,
                             progress: @escaping @Sendable (Double) -> Void) async throws -> CKRecord {
        try await inner.fetchAssetRecordRaw(id, assetField: assetField, to: destination, progress: progress)
    }

    func deleteRecordsRaw(_ ids: [CKRecord.ID]) async throws { try await inner.deleteRecordsRaw(ids) }
    func sendChanges() async throws { try await inner.sendChanges() }
    func sendChangesAtomically(saves: [CKRecord.ID], deletes: [CKRecord.ID]) async throws {
        try await inner.sendChangesAtomically(saves: saves, deletes: deletes)
    }
    func cancelOperations() async { await inner.cancelOperations() }
    func resetZoneBootstrap() async { await inner.resetZoneBootstrap() }
    func addPendingRecordZoneChanges(_ changes: [CKSyncEngine.PendingRecordZoneChange]) async {
        await inner.addPendingRecordZoneChanges(changes)
    }
}
