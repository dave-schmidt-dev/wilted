import Foundation
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// The phone's show-setting commands over the production CloudKit transport and the shared command
/// round fixture (`CommandRoundScenario`, compiled into this bundle). Driver counts are what the
/// counting driver saw; they are not network requests, because CKSyncEngine may split or merge them.
///
/// TODO(Task 3.2, held on the Mac receipts task): "one media acknowledgment per refresh" needs the
/// upstream Mac receipts and is not asserted here yet.
@MainActor
final class LibraryShowSettingsBoundaryTests: XCTestCase {
    private let owner = InMemoryCloudKitServer.defaultOwnerToken
    private let offsetFeed = try! ItemID(rawValue: "feed-offset")
    private let speedFeed = try! ItemID(rawValue: "feed-speed")

    private struct Rig {
        let scenario: CommandRoundScenario
        let model: LibraryAppModel
        let offsetIntent: LibraryIntent
        let speedIntent: LibraryIntent
        let offsetOutbox: URL
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("show-settings-boundary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func publishStats(_ rig: Rig, offsetRevision: Int64, offsetSeconds: Double = 30) async throws {
        try await rig.scenario.mac.counted.publishStats(LibraryStats(
            supportedIntentActions: ["setShowStartOffset", "setShowPlaybackSpeed"],
            showStartOffsets: [offsetFeed.rawValue: try LibraryShowStartOffset(
                feedID: offsetFeed, seconds: offsetSeconds, revision: offsetRevision)],
            showPlaybackSpeeds: [speedFeed.rawValue: try LibraryShowPlaybackSpeed(
                feedID: speedFeed, speed: 1, revision: offsetRevision)]))
    }

    /// A phone whose outbox already holds one unsent offset command and one unsent speed command, both
    /// based on revision 4, so the first refresh is the one that sends them.
    private func makeRig() async throws -> Rig {
        let scenario = try await CommandRoundScenario()
        let directory = try makeDirectory()
        let offsetIntent = try LibraryIntent.setShowStartOffset(
            feedID: offsetFeed, seconds: 90, basedOnRevision: 4, deviceID: "phone",
            createdAt: scenario.created, id: "offset-1")
        let speedIntent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: speedFeed, speed: 1.5, basedOnRevision: 4, deviceID: "phone",
            createdAt: scenario.created, id: "speed-1")
        let offsetOutbox = directory.appendingPathComponent("offsets.json")
        let speedOutbox = directory.appendingPathComponent("speeds.json")
        try LibraryShowStartOffsetOutbox(url: offsetOutbox).save(.init(
            ownerToken: owner, commands: [.init(intent: offsetIntent, sentAt: nil)]))
        try LibraryShowPlaybackSpeedOutbox(url: speedOutbox).save(.init(
            ownerToken: owner, commands: [.init(intent: speedIntent, sentAt: nil)]))
        let suite = "show-settings-boundary-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = LibraryAppModel(
            transport: scenario.phone.counted, store: FileLibraryStore(url: directory.appendingPathComponent("library.json")),
            deviceID: "phone", preferences: UserDefaults(suiteName: suite)!,
            showStartOffsetOutboxURL: offsetOutbox, showPlaybackSpeedOutboxURL: speedOutbox)
        let rig = Rig(scenario: scenario, model: model, offsetIntent: offsetIntent, speedIntent: speedIntent,
                      offsetOutbox: offsetOutbox)
        try await publishStats(rig, offsetRevision: 4)
        return rig
    }


    /// `CommandRoundScenario.phase` for main-actor bodies: what each device's driver and app calls did during `body`.
    private func phase(_ rig: Rig, _ body: @MainActor () async throws -> Void) async throws -> CommandRoundObservation {
        let (phone, mac) = (rig.scenario.phone, rig.scenario.mac)
        let before = (phone: phone.observation, mac: mac.observation)
        try await body()
        func delta(_ before: CommandRoundDeviceObservation, _ after: CommandRoundDeviceObservation) -> CommandRoundDeviceObservation {
            let driver = after.driver.since(before.driver)
            return CommandRoundDeviceObservation(driver: driver, app: after.app.since(before.app),
                                                 recordCalls: driver.recordCalls.map(\.description))
        }
        return CommandRoundObservation(phone: delta(before.phone, phone.observation), mac: delta(before.mac, mac.observation))
    }

    /// The Mac reads what the phone sent and answers with the given outcomes, the way its handlers do.
    private func macAnswers(_ rig: Rig, _ outcomes: [IntentOutcome]) async throws {
        let results = try await rig.scenario.mac.counted.publishIntentOutcomes(outcomes)
        XCTAssertEqual(Set(results.keys), Set(outcomes.map(\.intentID)))
        for (id, result) in results { XCTAssertNoThrow(try result.get(), "outcome \(id)") }
    }

    private func macSeesIntents(_ rig: Rig) async throws -> Set<String> {
        Set(try await rig.scenario.mac.counted.poll([.intents]).intents.map(\.id))
    }

    func testOneRefreshSendsOneOffsetAndOneSpeedCommandAndNothingElseWrites() async throws {
        let rig = try await makeRig()
        let round = try await phase(rig) { await rig.model.refresh() }

        XCTAssertEqual(round.phone.app["send(intent)"], 2, "one offset command and one speed command: \(round)")
        XCTAssertNotNil(rig.model.showStartOffsetCommands[offsetFeed.rawValue]?.sentAt, "\(round)")
        XCTAssertNotNil(rig.model.showPlaybackSpeedCommands[speedFeed.rawValue]?.sentAt, "\(round)")
        let seen = try await macSeesIntents(rig)
        XCTAssertEqual(seen, [rig.offsetIntent.id, rig.speedIntent.id], "each command reached the Mac once")
        let stored = await rig.scenario.allRecords(ofType: .intent)
        XCTAssertEqual(stored.count, 2, "no duplicate intent record")
        // measured by running the refresh: the device announcement, two intent records and two index
        // writes are the five single-record write requests; three owner lookups and no other record traffic.
        let expected = CloudKitDriverCounts(
            calls: [.currentAccountIdentity: 3, .ensureZone: 5, .fetchChangesInZones: 1, .fetchRecordsIfPresent: 6,
                    .sendChanges: 5, .addPendingRecordZoneChanges: 5],
            records: [.fetchChangesInZones: 1, .fetchRecordsIfPresent: 2, .sendChanges: 5, .addPendingRecordZoneChanges: 5])
        XCTAssertEqual(round.phone.driver, expected, "observed:\(round)")
        XCTAssertEqual(round.phone.driver.requested(for: .sendChanges), [1, 1, 1, 1, 1], "\(round)")
        XCTAssertEqual(round.mac.driver.totalCalls, 0, "the Mac is not asked during the phone's refresh: \(round)")
    }

    func testIdentityChecksAreChargedOnlyToTheIdentityCounter() async throws {
        let rig = try await makeRig()
        let round = try await phase(rig) { await rig.model.refresh() }
        let identity = round.phone.driver[.currentAccountIdentity]
        XCTAssertEqual(identity, 3, "measured owner lookups in one refresh: \(round)")
        XCTAssertFalse(round.phone.recordCalls.contains { $0.hasPrefix("currentAccountIdentity") },
                       "an identity check carries no records, so it is never a record call: \(round)")

        // An expired owner lookup costs exactly one identity request and no record traffic at all.
        let lookup = try await phase(rig) {
            await rig.scenario.phone.counted.expireOwnerLookup()
            try await rig.scenario.phone.counted.verifyOwner()
        }
        XCTAssertEqual(lookup.phone.driver, CloudKitDriverCounts(calls: [.currentAccountIdentity: 1]), "\(lookup)")
        XCTAssertEqual(lookup.phone.app, LibraryTransportCallCounts(calls: ["expireOwnerLookup": 1, "verifyOwner": 1]))
        XCTAssertEqual(lookup.mac.driver.totalCalls, 0, "the Mac was not asked: \(lookup)")
    }

    func testSeededMacOutcomesPinTheValuesUntilTheStatsCatchUp() async throws {
        let rig = try await makeRig()
        await rig.model.refresh()
        try await macAnswers(rig, [try .applied(for: rig.offsetIntent, at: rig.scenario.created),
                                   try .applied(for: rig.speedIntent, at: rig.scenario.created)])

        let applied = try await phase(rig) { await rig.model.refresh() }
        XCTAssertEqual(applied.phone.app["send(intent)"], 0, "an answered command is not sent again: \(applied)")
        XCTAssertEqual(applied.phone.driver[.sendChanges], 0, "\(applied)")
        XCTAssertEqual(rig.model.showStartOffsetCommands[offsetFeed.rawValue]?.appliedRevision, 5)
        XCTAssertEqual(rig.model.showPlaybackSpeedCommands[speedFeed.rawValue]?.appliedRevision, 5)
        XCTAssertEqual(rig.model.showStartOffsets[offsetFeed.rawValue]?.seconds, 30, "the stats still lag")
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: offsetFeed), 90, "the pinned offset wins over lagging stats")
        XCTAssertEqual(rig.model.showPlaybackSpeed(for: speedFeed), 1.5, "the pinned speed wins over lagging stats")

        await rig.model.refresh()
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: offsetFeed), 90, "a second refresh keeps the pin")
        guard case let .saved(saved) = LibraryShowStartOffsetOutbox(url: rig.offsetOutbox).load() else {
            return XCTFail("the pin must be durable")
        }
        XCTAssertEqual(saved.commands.first?.appliedRevision, 5)

        try await publishStats(rig, offsetRevision: 5, offsetSeconds: 90)
        await rig.model.refresh()
        XCTAssertNil(rig.model.showStartOffsetCommands[offsetFeed.rawValue], "caught-up stats release the pin")
        XCTAssertNil(rig.model.showPlaybackSpeedCommands[speedFeed.rawValue])
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: offsetFeed), 90, "the value now comes from the Mac")
    }

    func testAConflictOutcomeThenReapplySendsANewIntentIDOnTheRefreshedRevision() async throws {
        let rig = try await makeRig()
        await rig.model.refresh()
        try await macAnswers(rig, [try .rejected(
            for: rig.offsetIntent, reason: LibraryShowStartOffset.conflictReason, at: rig.scenario.created)])
        await rig.model.refresh()
        XCTAssertEqual(rig.model.showStartOffsetCommands[offsetFeed.rawValue]?.conflict, true)
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: offsetFeed), 30, "a conflicted edit shows the Mac's value")

        try await publishStats(rig, offsetRevision: 7, offsetSeconds: 45)
        let reapply = try await phase(rig) { await rig.model.reapplyShowStartOffset(for: offsetFeed) }
        let command = try XCTUnwrap(rig.model.showStartOffsetCommands[offsetFeed.rawValue])
        XCTAssertNotEqual(command.intent.id, rig.offsetIntent.id, "a reapply is a new request")
        XCTAssertEqual(command.basedOnRevision, 7)
        XCTAssertEqual(command.seconds, 90)
        XCTAssertEqual(reapply.phone.app["send(intent)"], 1, "\(reapply)")
        let seen = try await macSeesIntents(rig)
        XCTAssertEqual(seen, [rig.offsetIntent.id, rig.speedIntent.id, command.intent.id])
    }
}
