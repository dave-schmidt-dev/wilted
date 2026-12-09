import Foundation
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// The phone's app refresh sends its saved `mediaCached` acknowledgment alongside the show-setting
/// commands, over the production CloudKit transport and the shared command round fixture. Driver
/// counts are what the counting driver saw; they are not network requests.
@MainActor
final class LibraryMediaAckBoundaryTests: XCTestCase {
    private let owner = InMemoryCloudKitServer.defaultOwnerToken
    private let offsetFeed = try! ItemID(rawValue: "feed-offset")
    private let speedFeed = try! ItemID(rawValue: "feed-speed")
    private let entryID = try! ItemID(rawValue: "item-a")

    private struct Rig {
        let scenario: CommandRoundScenario
        let model: LibraryAppModel
        let ack: LibraryIntent
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("media-ack-boundary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// A phone holding an unsent offset command, an unsent speed command and an unsent media
    /// acknowledgment for an entry the Mac published, so the first refresh sends all three.
    private func makeRig() async throws -> Rig {
        let scenario = try await CommandRoundScenario()
        let directory = try makeDirectory()
        let offsetIntent = try LibraryIntent.setShowStartOffset(
            feedID: offsetFeed, seconds: 90, basedOnRevision: 4, deviceID: "phone",
            createdAt: scenario.created, id: "offset-1")
        let speedIntent = try LibraryIntent.setShowPlaybackSpeed(
            feedID: speedFeed, speed: 1.5, basedOnRevision: 4, deviceID: "phone",
            createdAt: scenario.created, id: "speed-1")
        let ack = try LibraryIntent.mediaCached(
            entryID: entryID, revisionID: RevisionID(rawValue: "rev-1"), deviceID: "phone",
            createdAt: scenario.created, id: "ack-1")
        let offsetOutbox = directory.appendingPathComponent("offsets.json")
        let speedOutbox = directory.appendingPathComponent("speeds.json")
        try LibraryShowStartOffsetOutbox(url: offsetOutbox).save(.init(
            ownerToken: owner, commands: [.init(intent: offsetIntent, sentAt: nil)]))
        try LibraryShowPlaybackSpeedOutbox(url: speedOutbox).save(.init(
            ownerToken: owner, commands: [.init(intent: speedIntent, sentAt: nil)]))
        try LibraryIntentOutbox(url: directory.appendingPathComponent("intents.json")).save(.init(
            // saved before the mirror knew an owner, so the first round keeps it
            ownerToken: nil, acknowledgements: [ack]))
        let suite = "media-ack-boundary-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let entry = try LibraryEntry(id: entryID, kind: .podcastEpisode, sourceID: ItemID(rawValue: "show"),
                                     title: "Episode", summary: "", publishedAt: Date(timeIntervalSince1970: 1_000))
        let pushed = try await scenario.mac.counted.push(changes: [
            PendingLibraryChange(localSeq: 1, change: .entry(entry), baseVersion: 0),
            PendingLibraryChange(localSeq: 2, change: .slot(try QueueSlot(entryID: entryID, sortKey: 0)), baseVersion: 0)])
        XCTAssertEqual(pushed.failures.count, 0, "\(pushed)")
        let model = LibraryAppModel(
            transport: scenario.phone.counted, store: FileLibraryStore(url: directory.appendingPathComponent("library.json")),
            deviceID: "phone", preferences: UserDefaults(suiteName: suite)!,
            outboxURL: directory.appendingPathComponent("intents.json"),
            showStartOffsetOutboxURL: offsetOutbox, showPlaybackSpeedOutboxURL: speedOutbox)
        return Rig(scenario: scenario, model: model, ack: ack)
    }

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

    func testOneRefreshSendsExactlyOneMediaAcknowledgmentAlongsideTheOffsetAndSpeedCommands() async throws {
        let rig = try await makeRig()
        XCTAssertEqual(rig.model.unacknowledgedMedia[entryID]?.id, rig.ack.id, "the outbox restored the saved acknowledgment")

        let round = try await phase(rig) { await rig.model.refresh() }

        XCTAssertEqual(round.phone.app["send(intent)"], 3, "offset, speed and one acknowledgment: \(round)")
        XCTAssertTrue(rig.model.unacknowledgedMedia.isEmpty, "the stored acknowledgment is cleared once sent: \(round)")
        XCTAssertNotNil(rig.model.showStartOffsetCommands[offsetFeed.rawValue]?.sentAt, "\(round)")
        XCTAssertNotNil(rig.model.showPlaybackSpeedCommands[speedFeed.rawValue]?.sentAt, "\(round)")
        let seen = Set(try await rig.scenario.mac.counted.poll([.intents]).intents.map(\.id))
        XCTAssertEqual(seen, ["offset-1", "speed-1", rig.ack.id], "each command reached the Mac once")
        let stored = await rig.scenario.allRecords(ofType: .intent)
        XCTAssertEqual(stored.count, 3, "one record per command, none duplicated")
        XCTAssertEqual(round.mac.driver.totalCalls, 0, "the Mac is not asked during the phone's refresh: \(round)")

        let again = try await phase(rig) { await rig.model.refresh() }
        XCTAssertEqual(again.phone.app["send(intent)"], 0, "a sent acknowledgment is not sent again: \(again)")
        XCTAssertEqual(again.phone.driver[.sendChanges], 0, "\(again)")
        let afterAgain = await rig.scenario.allRecords(ofType: .intent)
        XCTAssertEqual(afterAgain.count, 3)
    }
}
