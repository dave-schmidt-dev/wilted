import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltediOS

@MainActor
final class LibraryShowStartOffsetOutboxTests: XCTestCase {
    func testVersionedOffsetCommandAndCachedMacPolicySurviveRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("show-offset-outbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = try ItemID(rawValue: "feed-offset")
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: feed, seconds: 90, basedOnRevision: 4, deviceID: "phone", id: "offset-command")
        let command = LibraryShowStartOffsetOutbox.Command(intent: intent, sentAt: nil)
        let offset = try LibraryShowStartOffset(feedID: feed, seconds: 45, revision: 4)
        let saved = LibraryShowStartOffsetOutbox.Saved(
            ownerToken: "sha256:owner", offsets: [feed.rawValue: offset], commands: [command])
        let outbox = LibraryShowStartOffsetOutbox(url: directory.appendingPathComponent("offsets.json"))

        try outbox.save(saved)

        guard case let .saved(restored) = outbox.load() else {
            return XCTFail("Expected the saved owner-bound offset command")
        }
        XCTAssertEqual(restored, saved)
        XCTAssertEqual(restored.commands.first?.intent.id, "offset-command")
        XCTAssertEqual(restored.commands.first?.sentAt, nil)
    }

    func testUnreadableOutboxAndExistingRecoveryCopyStayUntouched() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("show-offset-outbox-unreadable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("offsets.json")
        let recovery = directory.appendingPathComponent("offsets.unreadable.json")
        let damaged = Data("damaged offset state".utf8)
        let priorRecovery = Data("prior recovery copy".utf8)
        try damaged.write(to: url)
        try priorRecovery.write(to: recovery)
        let outbox = LibraryShowStartOffsetOutbox(url: url)

        XCTAssertEqual(outbox.load(), .unreadable)
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        XCTAssertEqual(try Data(contentsOf: recovery), priorRecovery)
    }

    func testDelayedSendReservesFeedUntilMacAcceptsFirstEdit() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("show-offset-delayed-send-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = try ItemID(rawValue: "feed-offset")
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
        try await mac.push(changes: [PendingLibraryChange(
            localSeq: 1,
            change: .source(LibrarySource(id: feed, kind: .podcastFeed, title: "The Show")),
            baseVersion: 0
        )])
        try await mac.publishStats(LibraryStats(supportedIntentActions: ["setShowStartOffset"]))

        let script = OutboxSendScript(.hold)
        let outboxURL = directory.appendingPathComponent("show-offsets.json")
        let suite = "show-offset-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = LibraryAppModel(
            transport: OutboxScriptedTransport(
                base: InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner"),
                script: script),
            store: FileLibraryStore(url: directory.appendingPathComponent("library.json")),
            deviceID: "phone", preferences: UserDefaults(suiteName: suite)!,
            showStartOffsetOutboxURL: outboxURL)
        await model.refresh()
        XCTAssertEqual(model.macSupportsShowStartOffsets, true)

        let firstEdit = Task { await model.setShowStartOffset(90, for: feed) }
        let sendStarted = await waitOnClock { script.attempts.count == 1 }
        XCTAssertTrue(sendStarted, "the first edit reaches the delayed send")
        let pending = try XCTUnwrap(model.showStartOffsetCommands[feed.rawValue])
        XCTAssertNotNil(pending.reservedAt, "the feed is reserved before transport yields")
        guard case let .saved(savedWhileSending) = LibraryShowStartOffsetOutbox(url: outboxURL).load() else {
            return XCTFail("the in-flight reservation should be durable")
        }
        XCTAssertEqual(savedWhileSending.commands.first?.intent.id, pending.intent.id)
        XCTAssertNotNil(savedWhileSending.commands.first?.reservedAt)

        await model.setShowStartOffset(120, for: feed)
        let afterSecondEdit = try XCTUnwrap(model.showStartOffsetCommands[feed.rawValue])
        XCTAssertEqual(afterSecondEdit.intent.id, pending.intent.id)
        XCTAssertEqual(afterSecondEdit.seconds, 90)
        XCTAssertEqual(script.attempts, [pending.intent.id], "a second picker edit cannot replace or duplicate the send")

        script.release()
        await firstEdit.value
        XCTAssertNotNil(model.showStartOffsetCommands[feed.rawValue]?.sentAt)
        XCTAssertNil(model.showStartOffsetCommands[feed.rawValue]?.reservedAt)
        let accepted = try await mac.listIntents().map(\.id)
        XCTAssertEqual(accepted, [pending.intent.id])
    }

    func testRelaunchClearsDurableReservationAndRetriesSameIntentID() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("show-offset-relaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = try ItemID(rawValue: "feed-offset")
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
        try await mac.push(changes: [PendingLibraryChange(
            localSeq: 1,
            change: .source(LibrarySource(id: feed, kind: .podcastFeed, title: "The Show")),
            baseVersion: 0
        )])
        try await mac.publishStats(LibraryStats(supportedIntentActions: ["setShowStartOffset"]))

        let intent = try LibraryIntent.setShowStartOffset(
            feedID: feed, seconds: 90, basedOnRevision: 0, deviceID: "phone", id: "offset-crash-window")
        let outboxURL = directory.appendingPathComponent("show-offsets.json")
        let reservationTime = Date(timeIntervalSince1970: 1_800_000_000)
        try LibraryShowStartOffsetOutbox(url: outboxURL).save(.init(
            ownerToken: "fixture-owner",
            commands: [.init(intent: intent, sentAt: nil, reservedAt: reservationTime)]))

        let script = OutboxSendScript(.deliver)
        let suite = "show-offset-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = LibraryAppModel(
            transport: OutboxScriptedTransport(
                base: InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner"),
                script: script),
            store: FileLibraryStore(url: directory.appendingPathComponent("library.json")),
            deviceID: "phone", preferences: UserDefaults(suiteName: suite)!,
            showStartOffsetOutboxURL: outboxURL)
        let restored = try XCTUnwrap(model.showStartOffsetCommands[feed.rawValue])
        XCTAssertEqual(restored.intent.id, intent.id)
        XCTAssertEqual(restored.seconds, 90)
        XCTAssertNil(restored.reservedAt, "a recovered reservation is released for retry")
        guard case let .saved(recovered) = LibraryShowStartOffsetOutbox(url: outboxURL).load() else {
            return XCTFail("the recovered reservation should remain on disk")
        }
        XCTAssertNil(recovered.commands.first?.reservedAt)
        XCTAssertEqual(recovered.commands.first?.intent.id, intent.id)

        await model.refresh()
        XCTAssertEqual(script.attempts, [intent.id])
        XCTAssertNotNil(model.showStartOffsetCommands[feed.rawValue]?.sentAt)
        let accepted = try await mac.listIntents().map(\.id)
        XCTAssertEqual(accepted, [intent.id])
    }

    // MARK: Applied pin

    private struct Rig {
        let model: LibraryAppModel
        let mac: InMemoryLibraryTransport
        let phone: LibraryTransport
        let feed: ItemID
        let outboxURL: URL
    }

    private func makeRig(
        initial: LibraryShowStartOffset?, rawOffsets: [String: LibraryRawJSON] = [:], script: OutboxSendScript? = nil
    ) async throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("show-offset-pin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let feed = try ItemID(rawValue: "feed-offset")
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
        try await mac.push(changes: [PendingLibraryChange(
            localSeq: 1, change: .source(LibrarySource(id: feed, kind: .podcastFeed, title: "The Show")), baseVersion: 0)])
        try await mac.publishStats(LibraryStats(
            supportedIntentActions: ["setShowStartOffset"],
            showStartOffsets: initial.map { [feed.rawValue: $0] }))
        let base = InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner")
        let phone: LibraryTransport = script.map { OutboxScriptedTransport(base: base, script: $0) } ?? base
        let suite = "show-offset-pin-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
        let outboxURL = directory.appendingPathComponent("show-offsets.json")
        if !rawOffsets.isEmpty {
            try LibraryShowStartOffsetOutbox(url: outboxURL).save(.init(ownerToken: "fixture-owner", rawOffsets: rawOffsets))
        }
        let model = LibraryAppModel(
            transport: phone, store: FileLibraryStore(url: directory.appendingPathComponent("library.json")),
            deviceID: "phone", preferences: preferences, showStartOffsetOutboxURL: outboxURL)
        await model.refresh()
        return Rig(model: model, mac: mac, phone: phone, feed: feed, outboxURL: outboxURL)
    }

    private func publishOffset(_ rig: Rig, seconds: Double, revision: Int64) async throws {
        let value = try LibraryShowStartOffset(feedID: rig.feed, seconds: seconds, revision: revision)
        try await rig.mac.publishStats(LibraryStats(
            supportedIntentActions: ["setShowStartOffset"], showStartOffsets: [rig.feed.rawValue: value]))
    }

    private func refreshOffsets(_ rig: Rig) async {
        let generation = await rig.phone.operationGeneration()
        await rig.model.refreshShowStartOffsetStats(
            owner: "fixture-owner", generation: generation,
            storeIdentity: ObjectIdentifier(rig.model.store as AnyObject))
    }

    private func applyEdit(_ rig: Rig, seconds: Double) async throws -> LibraryShowStartOffsetOutbox.Command {
        await rig.model.setShowStartOffset(seconds, for: rig.feed)
        let command = try XCTUnwrap(rig.model.showStartOffsetCommands[rig.feed.rawValue])
        rig.model.resolveShowStartOffsetOutcomes([try .applied(for: command.intent, at: Date())])
        return command
    }

    func testAppliedOffsetSurvivesLowerRevisionStats() async throws {
        let rig = try await makeRig(initial: try LibraryShowStartOffset(feedID: try ItemID(rawValue: "feed-offset"), seconds: 30, revision: 4))
        _ = try await applyEdit(rig, seconds: 90)
        XCTAssertEqual(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.appliedRevision, 5)
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: rig.feed), 90)

        await refreshOffsets(rig)
        XCTAssertEqual(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.appliedRevision, 5,
                       "stats still at the base revision are projection lag")
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: rig.feed), 90)
        guard case let .saved(saved) = LibraryShowStartOffsetOutbox(url: rig.outboxURL).load() else {
            return XCTFail("the pin must be durable")
        }
        XCTAssertEqual(saved.commands.first?.appliedRevision, 5)

        await rig.model.setShowStartOffset(120, for: rig.feed)
        XCTAssertEqual(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.seconds, 90, "an edit waits for the pin to clear")

        try await publishOffset(rig, seconds: 90, revision: 5)
        await refreshOffsets(rig)
        XCTAssertNil(rig.model.showStartOffsetCommands[rig.feed.rawValue])
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: rig.feed), 90)
    }

    func testPlaybackUsesPinnedOffset() async throws {
        let rig = try await makeRig(initial: try LibraryShowStartOffset(feedID: try ItemID(rawValue: "feed-offset"), seconds: 30, revision: 4))
        _ = try await applyEdit(rig, seconds: 90)
        await refreshOffsets(rig)
        XCTAssertEqual(rig.model.showStartOffsets[rig.feed.rawValue]?.seconds, 30)
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: rig.feed), 90,
                       "the getter playback reads prefers the pinned value over lagging stats")
    }

    func testResetMacRevisionClearsPinAndAllowsEdit() async throws {
        let rig = try await makeRig(initial: try LibraryShowStartOffset(feedID: try ItemID(rawValue: "feed-offset"), seconds: 30, revision: 5))
        _ = try await applyEdit(rig, seconds: 90)
        XCTAssertEqual(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.appliedRevision, 6)

        try await publishOffset(rig, seconds: 20, revision: 1)
        await refreshOffsets(rig)
        XCTAssertNil(rig.model.showStartOffsetCommands[rig.feed.rawValue], "a Mac reset clears the pin")
        XCTAssertEqual(rig.model.showStartOffsetSeconds(for: rig.feed), 20)

        await rig.model.setShowStartOffset(60, for: rig.feed)
        let next = try XCTUnwrap(rig.model.showStartOffsetCommands[rig.feed.rawValue])
        XCTAssertEqual(next.seconds, 60)
        XCTAssertEqual(next.basedOnRevision, 1)
    }

    func testVersionOneOutboxFromBeforeAppliedRevisionLoads() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("show-offset-v1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = try ItemID(rawValue: "feed-offset")
        let intent = try LibraryIntent.setShowStartOffset(
            feedID: feed, seconds: 90, basedOnRevision: 4, deviceID: "phone", id: "offset-old")
        let url = directory.appendingPathComponent("offsets.json")
        let outbox = LibraryShowStartOffsetOutbox(url: url)
        try outbox.save(.init(ownerToken: "sha256:owner", commands: [.init(intent: intent, sentAt: nil)]))
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let saved = try XCTUnwrap(written?["saved"] as? [String: Any])
        let commands = try XCTUnwrap(saved["commands"] as? [[String: Any]])
        XCTAssertFalse(commands.contains { $0.keys.contains("appliedRevision") },
                       "a command without a pin writes the exact pre-pin shape")

        guard case let .saved(loaded) = outbox.load() else { return XCTFail("a version-1 file without the pin must load") }
        XCTAssertEqual(loaded.commands.first?.intent.id, "offset-old")
        XCTAssertNil(loaded.commands.first?.appliedRevision)
    }

    func testConflictReapplyRefreshesStatsAndSendsRefreshedRevision() async throws {
        let rig = try await makeRig(initial: try LibraryShowStartOffset(feedID: try ItemID(rawValue: "feed-offset"), seconds: 30, revision: 4))
        await rig.model.setShowStartOffset(90, for: rig.feed)
        let conflict = try XCTUnwrap(rig.model.showStartOffsetCommands[rig.feed.rawValue])
        rig.model.resolveShowStartOffsetOutcomes([try .rejected(
            for: conflict.intent, reason: LibraryAppModel.showStartOffsetConflictReason, at: Date())])
        XCTAssertTrue(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.conflict == true)

        try await publishOffset(rig, seconds: 45, revision: 7)
        await rig.model.reapplyShowStartOffset(for: rig.feed)
        let reapplied = try XCTUnwrap(rig.model.showStartOffsetCommands[rig.feed.rawValue])
        XCTAssertNotEqual(reapplied.intent.id, conflict.intent.id)
        XCTAssertEqual(reapplied.seconds, 90)
        XCTAssertEqual(reapplied.basedOnRevision, 7, "reapply refreshed stats before building the new command")
    }

    func testUndecodableOffsetEntrySurvivesRestoreAnUnrelatedEditAndSave() async throws {
        let bad: [String: LibraryRawJSON] = ["feed-bad": .object(["feedID": .string("feed-bad"), "seconds": .string("soon"), "huge": .unsigned(UInt64.max)])]
        let rig = try await makeRig(initial: nil, rawOffsets: bad)
        await rig.model.setShowStartOffset(90, for: rig.feed)
        XCTAssertNotNil(rig.model.showStartOffsetCommands[rig.feed.rawValue])
        guard case let .saved(saved) = LibraryShowStartOffsetOutbox(url: rig.outboxURL).load() else {
            return XCTFail("the outbox must stay readable")
        }
        XCTAssertEqual(saved.rawOffsets, bad, "a bad entry is written back after restore and an unrelated edit")
        XCTAssertEqual(saved.commands.count, 1)
    }

    func testUndecodableOffsetEntryIsDroppedWithTheOwnerState() async throws {
        let rig = try await makeRig(initial: nil, rawOffsets: ["feed-bad": .string("x")])
        rig.model.discardShowStartOffsetsAfterAccountChange()
        guard case let .saved(saved) = LibraryShowStartOffsetOutbox(url: rig.outboxURL).load() else {
            return XCTFail("the outbox must stay readable")
        }
        XCTAssertTrue(saved.rawOffsets.isEmpty, "another owner's raw entries are cleared on an account reset")
    }

    func testMissingMacEntryForAPinnedEditBasedOnARevisionClearsAsAMacReset() async throws {
        let rig = try await makeRig(initial: try LibraryShowStartOffset(feedID: try ItemID(rawValue: "feed-offset"), seconds: 30, revision: 5))
        _ = try await applyEdit(rig, seconds: 90)
        XCTAssertEqual(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.appliedRevision, 6)

        try await rig.mac.publishStats(LibraryStats(supportedIntentActions: ["setShowStartOffset"], showStartOffsets: [:]))
        await refreshOffsets(rig)
        XCTAssertNil(rig.model.showStartOffsetCommands[rig.feed.rawValue], "no Mac entry after a based-on revision is a reset")
        await rig.model.setShowStartOffset(60, for: rig.feed)
        XCTAssertEqual(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.seconds, 60)
    }

    func testMissingMacEntryForAPinnedEditBasedOnZeroStaysPinnedAsLag() async throws {
        let rig = try await makeRig(initial: nil)
        _ = try await applyEdit(rig, seconds: 90)
        XCTAssertEqual(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.appliedRevision, 1)
        await refreshOffsets(rig)
        XCTAssertEqual(rig.model.showStartOffsetCommands[rig.feed.rawValue]?.appliedRevision, 1,
                       "a missing entry for a revision-0 edit is projection lag")
    }

    func testReapplyDoesNotResendWhenANewerEditReplacedTheConflictDuringRefresh() async throws {
        let script = OutboxSendScript(.deliver)
        let rig = try await makeRig(initial: try LibraryShowStartOffset(feedID: try ItemID(rawValue: "feed-offset"), seconds: 30, revision: 4), script: script)
        await rig.model.setShowStartOffset(90, for: rig.feed)
        let conflict = try XCTUnwrap(rig.model.showStartOffsetCommands[rig.feed.rawValue])
        rig.model.resolveShowStartOffsetOutcomes([try .rejected(
            for: conflict.intent, reason: LibraryAppModel.showStartOffsetConflictReason, at: Date())])
        script.runOnNextStatsRead { [model = rig.model, feed = rig.feed] in
            await model.setShowStartOffset(120, for: feed)
            if let newer = model.showStartOffsetCommands[feed.rawValue] {
                model.resolveShowStartOffsetOutcomes([try! .rejected(
                    for: newer.intent, reason: LibraryAppModel.showStartOffsetConflictReason, at: Date())])
            }
        }

        await rig.model.reapplyShowStartOffset(for: rig.feed)

        let current = try XCTUnwrap(rig.model.showStartOffsetCommands[rig.feed.rawValue])
        XCTAssertEqual(current.seconds, 120, "the newer edit stays; the stale 90 is not reapplied")
        XCTAssertNotEqual(current.intent.id, conflict.intent.id)
        XCTAssertEqual(script.attempts.count, 2, "only the original and the newer edit were sent")
    }
}
