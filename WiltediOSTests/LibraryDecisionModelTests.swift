import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

final class DecisionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 1_700_000_000
    var now: Date { lock.withLock { Date(timeIntervalSince1970: time) } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

/// Drives the phone's decision actions against the in-memory transport, with a "mac" writer that
/// publishes state and answers intents. No CloudKit and no real waiting.
@MainActor
final class LibraryDecisionModelTests: XCTestCase {
    private var server = InMemoryLibraryServer(writerDeviceID: "mac")
    private lazy var mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
    private var clock = DecisionClock()
    private var versions: [LibraryRecordKey: UInt64] = [:]
    private var localSeq: UInt64 = 0

    /// Starts the next case of a table-driven test from an empty fixture: a new server, Mac and clock.
    private func freshFixture() {
        server = InMemoryLibraryServer(writerDeviceID: "mac")
        mac = InMemoryLibraryTransport(deviceID: "mac", server: server, verifiedOwnerToken: "fixture-owner")
        clock = DecisionClock()
        versions = [:]
        localSeq = 0
    }

    private func id(_ raw: String) -> ItemID { try! ItemID(rawValue: raw) }

    private func entry(_ raw: String, removal: LibraryRemoval = .none, kind: LibraryKind = .podcastEpisode) throws -> LibraryEntry {
        try LibraryEntry(
            id: id(raw), kind: kind, sourceID: id("show"), title: "Title \(raw)", summary: "",
            publishedAt: Date(timeIntervalSince1970: 1_600_000_000), durationSeconds: 600, removal: removal,
            removedAt: removal == .none ? nil : Date(timeIntervalSince1970: 1_650_000_000))
    }

    private func macPush(_ changes: [LibraryChange]) async throws {
        let pending = changes.map { change -> PendingLibraryChange in
            localSeq += 1
            return PendingLibraryChange(localSeq: localSeq, change: change, baseVersion: versions[change.key] ?? 0)
        }
        let result = try await mac.push(changes: pending)
        XCTAssertTrue(result.failures.isEmpty)
        for ack in result.acknowledged { versions[ack.key] = ack.version }
    }

    /// Larder: a, b, c in that order. Not queued, so not on the phone: fresh (New), old (retired), gone (dismissed).
    private func seed() async throws {
        try await macPush([
            .source(LibrarySource(id: id("show"), kind: .podcastFeed, title: "The Show")),
            .entry(try entry("fresh")), .entry(try entry("a")), .entry(try entry("b")), .entry(try entry("c")),
            .entry(try entry("old", removal: .retired)), .entry(try entry("gone", removal: .dismissed)),
            .entry(try entry("article", kind: "article")),
            .slot(try QueueSlot(entryID: id("a"), sortKey: 0)),
            .slot(try QueueSlot(entryID: id("b"), sortKey: 1)),
            .slot(try QueueSlot(entryID: id("c"), sortKey: 2)),
        ])
    }

    /// The Mac offering ready audio for `raw`, which is what puts a queued row on the phone.
    private func offerAudio(_ raw: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("decision-audio-\(UUID().uuidString)")
        try Data([1, 2, 3]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let offer = try PreparedMediaFixture.certified(LibraryMediaOffer(
            entryID: id(raw), revisionID: RevisionID(rawValue: "rev-1"),
            contentHash: PreparedMediaFixture.hash(Data([1, 2, 3])), byteCount: 3, mediaType: "audio/mp4"))
        try await mac.publishMedia(offer: offer, fileURL: file)
    }

    private func makeModel() -> LibraryAppModel {
        let clock = clock
        let mirror = FileManager.default.temporaryDirectory.appendingPathComponent("decision-mirror-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: mirror) }
        UserDefaults(suiteName: "library-decision-tests")!.removePersistentDomain(forName: "library-decision-tests")
        return LibraryAppModel(
            transport: InMemoryLibraryTransport(deviceID: "phone", server: server, verifiedOwnerToken: "fixture-owner"), store: FileLibraryStore(url: mirror), deviceID: "phone",
            decisionTiming: LibraryDecisionTiming(confirmationTimeout: 60),
            preferences: UserDefaults(suiteName: "library-decision-tests")!,
            now: { clock.now }, timeZone: TimeZone(identifier: "UTC")!)
    }

    private func startedOnMac(_ raw: String, position: Double = 30) async throws {
        let record = try DevicePlaybackPosition(
            deviceID: "mac", entryID: id(raw), revision: RevisionID(rawValue: "rev-1"), positionSeconds: position, isPlaying: false, epoch: 1)
        try await mac.publish(record, as: .progress)
    }

    private func intents() async throws -> [LibraryIntent] { try await mac.listIntents() }

    private func publishNewEpisodeCapability(_ enabled: Bool) async throws {
        try await mac.publishStats(LibraryStats(supportedIntentActions: enabled ? ["decideNewEpisode"] : []))
    }

    private func firstIntent() async throws -> LibraryIntent {
        let all = try await intents()
        return try XCTUnwrap(all.first)
    }

    private func macAnswers(_ intent: LibraryIntent, applied: Bool, reason: String = IntentOutcome.reasonNotApplicable) async throws {
        let outcome = applied
            ? try IntentOutcome.applied(for: intent, at: clock.now)
            : try IntentOutcome.rejected(for: intent, reason: reason, at: clock.now)
        try await mac.publishIntentOutcome(outcome)
    }

    private func ids(_ rows: [LibraryRow]) -> [String] { rows.map(\.id.rawValue) }

    // MARK: eligibility

    func testOnlyQueuedRowsExistAndNewOrRemovedEntriesNeverAppear() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(ids(model.queued), ["a", "b", "c"])
    }

    func testPhoneNewEpisodesProjectionUsesPublishedQueueAndAssociationState() async throws {
        try await seed()
        try await publishNewEpisodeCapability(true)
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.newEpisodeRows.map { $0.id.rawValue }, ["fresh"])
        XCTAssertTrue(model.newEpisodeRows[0].memberIDs.contains(id("fresh")))
        XCTAssertFalse(model.newEpisodeRows.contains { ["a", "old", "gone"].contains($0.id.rawValue) })
    }

    func testOlderMacCapabilityKeepsNewEpisodeVisibleAndSendsNothing() async throws {
        try await seed()
        try await publishNewEpisodeCapability(false)
        let model = makeModel()
        await model.refresh()
        await model.chooseNewEpisode(.keep, entryID: id("fresh"))
        XCTAssertEqual(model.newEpisodeRows.map { $0.id.rawValue }, ["fresh"])
        XCTAssertTrue(model.decisions.isEmpty)
        let sent = try await intents()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(model.newEpisodeNotice, LibraryAppModel.updateMacNewEpisodesText)
    }

    func testConcurrentNewEpisodeChoicesFromTwoSurfacesSendOneConditionalIntent() async throws {
        try await seed()
        try await publishNewEpisodeCapability(true)
        let model = makeModel()
        await model.refresh()
        let firstSurface = Task { @MainActor in await model.chooseNewEpisode(.keep, entryID: id("fresh")) }
        let secondSurface = Task { @MainActor in await model.chooseNewEpisode(.skip, entryID: id("fresh")) }
        await firstSurface.value
        await secondSurface.value
        let sent = try await intents()
        XCTAssertEqual(sent.count, 1)
        guard case .decideNewEpisode(entryID: id("fresh"), decision: _) = sent[0].action else {
            return XCTFail("The phone must send the conditional New episode action")
        }
        XCTAssertEqual(model.decisions.count, 1)
        XCTAssertEqual(model.newEpisodeRows.map { $0.id.rawValue }, ["fresh"], "pending choices do not remove the authoritative New row")
    }

    func testUnansweredNewEpisodeChoiceShowsPendingOnMacAndKeepsItsRow() async throws {
        try await seed()
        try await publishNewEpisodeCapability(true)
        let model = makeModel()
        await model.refresh()
        await model.chooseNewEpisode(.keep, entryID: id("fresh"))

        clock.advance(61)
        await model.refresh()

        let row = try XCTUnwrap(model.newEpisodeRows.first)
        XCTAssertEqual(model.newEpisodeStatus(for: row), "Pending on Mac. Your last published list is still shown.")
        XCTAssertEqual(model.newEpisodeRows.map(\.id.rawValue), ["fresh"])
        XCTAssertEqual(model.decisions.count, 1)
    }

    func testTypedNewEpisodeConflictSettlesPendingRequestAndKeepsCurrentRow() async throws {
        try await seed()
        try await publishNewEpisodeCapability(true)
        let model = makeModel()
        await model.refresh()
        await model.chooseNewEpisode(.skip, entryID: id("fresh"))
        let sent = try await intents()
        let intent = try XCTUnwrap(sent.first)
        try await mac.publishIntentOutcome(.rejectedNewEpisode(for: intent, currentState: .kept, at: clock.now))
        await model.refresh()
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertEqual(model.newEpisodeConflictStates[id("fresh")], .kept)
        XCTAssertEqual(model.newEpisodeStatus(for: try XCTUnwrap(model.newEpisodeRows.first)), "Your Mac already kept this episode.")
        XCTAssertEqual(model.newEpisodeRows.map { $0.id.rawValue }, ["fresh"])
    }

    func testTypedConflictRemainsNamedAndDismissibleAfterNewRowDisappears() async throws {
        try await seed()
        try await publishNewEpisodeCapability(true)
        let model = makeModel()
        await model.refresh()
        await model.chooseNewEpisode(.skip, entryID: id("fresh"))
        let intent = try await firstIntent()

        try await macPush([.slot(try QueueSlot(entryID: id("fresh"), sortKey: 3))])
        try await mac.publishIntentOutcome(.rejectedNewEpisode(
            for: intent, currentState: .kept, at: clock.now))
        await model.refresh()

        XCTAssertFalse(model.newEpisodeRows.contains { $0.id == id("fresh") })
        let notice = try XCTUnwrap(model.unlistedNewEpisodeConflictNotices.first)
        XCTAssertEqual(notice.entryID, id("fresh"))
        XCTAssertEqual(notice.title, "Title fresh")
        XCTAssertEqual(notice.state, .kept)
        model.dismissNewEpisodeConflict(notice.entryID)
        XCTAssertTrue(model.unlistedNewEpisodeConflictNotices.isEmpty)
        XCTAssertNil(model.newEpisodeConflictStates[notice.entryID])
    }

    /// A library account change clears the decisions, their notices and the new-episode conflict maps together.
    func testNewEpisodeConflictNoticeIsClearedWhenLibraryAccountChanges() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        let entryID = id("fresh")
        model.newEpisodeConflictStates[entryID] = .skipped
        model.newEpisodeConflictNotices[entryID] = LibraryNewEpisodeConflictNotice(
            entryID: entryID, title: "Title fresh", state: .skipped, decidedAt: clock.now)

        model.discardDecisionsAfterAccountChange()

        XCTAssertTrue(model.newEpisodeConflictStates.isEmpty)
        XCTAssertTrue(model.newEpisodeConflictNotices.isEmpty)
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertTrue(model.decisionNotices.isEmpty)
    }

    func testRemoveAndMarkDoneAreOfferedOnStartedAndUnstartedPodcasts() async throws {
        try await seed()
        try await startedOnMac("a")
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.decisionActions(for: model.queued[0]), [.removeFromLarder, .markDone])
        XCTAssertEqual(model.decisionActions(for: model.queued[1]), [.removeFromLarder, .markDone])
    }

    func testNonPodcastCompletionActionsRetainStartedAndDownloadedEligibility() {
        // Explicit legacy cases include started+completed: the old rule admitted
        // every started row, independently of its completed date or local audio.
        let cases: [(started: Bool, onPhone: Bool, completed: Bool, offersCompletion: Bool)] = [
            (false, false, false, false),
            (false, false, true, false),
            (false, true, false, true),
            (false, true, true, false),
            (true, false, false, true),
            (true, false, true, true),
            (true, true, false, true),
            (true, true, true, true),
        ]
        for kind in [LibraryKind.audiobook, .report, .article] {
            for scenario in cases {
                var row = LibraryRow(
                    id: id("legacy-completion"), title: "Legacy item", showTitle: "Fixture",
                    durationText: nil, removal: .none, publishedAt: clock.now,
                    removalText: nil, checkpointText: nil)
                row.kind = kind
                row.isStarted = scenario.started
                row.completedAt = scenario.completed ? clock.now : nil
                let expected: [LibraryDecisionAction] = scenario.offersCompletion
                    ? [.removeFromLarder, .markDone] : [.removeFromLarder]
                XCTAssertEqual(LibraryRowActions.actions(for: row, onPhone: scenario.onPhone), expected,
                               "kind=\(kind) started=\(scenario.started) onPhone=\(scenario.onPhone) completed=\(scenario.completed)")
            }
        }
    }

    func testPodcastCompletionActionsDependOnCompletionRatherThanStartedOrDownloadedState() {
        for started in [false, true] {
            for onPhone in [false, true] {
                var row = LibraryRow(
                    id: id("podcast-completion"), title: "Podcast", showTitle: "Fixture",
                    durationText: nil, removal: .none, publishedAt: clock.now,
                    removalText: nil, checkpointText: nil)
                row.isStarted = started
                XCTAssertEqual(LibraryRowActions.actions(for: row, onPhone: onPhone), [.removeFromLarder, .markDone],
                               "unfinished podcasts offer completion even before playback or download")
                row.completedAt = clock.now
                XCTAssertEqual(LibraryRowActions.actions(for: row, onPhone: onPhone), [.removeFromLarder],
                               "a completed podcast cannot be completed again")
            }
        }
    }

    func testAnIneligibleDecisionSendsNothing() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.markDone, entryID: id("fresh"))  // not a queued episode
        await model.decide(.removeFromLarder, entryID: id("fresh"))  // not on the phone's list
        await model.decide(.removeFromLarder, entryID: id("gone"))   // dismissed on the Mac
        let sent = try await intents()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(model.decisions.isEmpty)
    }

    // MARK: optimistic apply

    func testRemoveFromLarderRemovesTheRowAtOnceAndSendsAnIntent() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        XCTAssertEqual(ids(model.queued), ["a", "c"])
        XCTAssertEqual(model.decisionStatus(for: id("b")), .waiting)
        let sent = try await intents()
        XCTAssertEqual(sent.map(\.action), [.removeFromLarder(entryID: id("b"))])
        XCTAssertEqual(sent.first?.deviceID, "phone")
        XCTAssertTrue(model.decisions.first?.isSent == true)
    }

    func testRemoveFromLarderAndMarkDoneRemoveRowsAndASecondDecisionIsIgnored() async throws {
        try await seed()
        try await startedOnMac("b")
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("a"))
        await model.decide(.markDone, entryID: id("b"))
        XCTAssertEqual(ids(model.queued), ["c"])
        // A second decision for an entry with one in flight is ignored.
        await model.decide(.removeFromLarder, entryID: id("a"))
        let count = try await intents().count
        XCTAssertEqual(count, 2)
    }

    func testEpisodesStartedOnTheMacListFirst() async throws {
        try await seed()
        for raw in ["a", "b", "c"] { try await offerAudio(raw) }
        try await startedOnMac("c")
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(ids(model.visibleRows), ["c", "a", "b"], "a position synced from the Mac pins the episode first")
    }

    func testACompletedEpisodeIsNeverPinnedAndTheNewestPlayLeads() async throws {
        try await seed()
        for raw in ["a", "b", "c"] { try await offerAudio(raw) }
        try await startedOnMac("a", position: 20)
        try await startedOnMac("b", position: 40)
        try await macPush([.listening(ListeningRecord(
            itemID: id("a"), completedAt: Date(timeIntervalSince1970: 1_700_000_000), updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            deviceID: "mac"))])
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(Set(model.progress.keys), [id("b")], "a completed episode does not count as in progress")
        XCTAssertEqual(ids(model.visibleRows), ["b", "c", "a"], "in progress first, completed last")
    }

    func testSiriListsAndShowsPutInProgressFirstToo() async throws {
        try await seed()
        for raw in ["a", "b", "c"] { try await offerAudio(raw) }
        try await startedOnMac("b")
        let model = makeModel()
        await model.refresh()
        for raw in ["a", "b", "c"] { model.media[id(raw)] = .onPhone }
        let snapshot = await LibraryVoiceTarget(model: model, player: LibraryPlayer.live()).voiceSnapshot()
        XCTAssertEqual(snapshot.downloaded.map(\.id.rawValue), ["b", "a", "c"])
        XCTAssertEqual(VoiceCommandPlanner.plan(.playNext(show: nil), snapshot: snapshot).action, .play(id("b")))
    }

    func testAppliedOutcomeHoldsTheDisplayUntilThePublishCatchesUp() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        let intent = try await firstIntent()
        try await macAnswers(intent, applied: true)
        await model.refresh() // outcome seen, publish not yet
        XCTAssertEqual(model.decisionStatus(for: id("b")), .confirming)
        XCTAssertEqual(ids(model.queued), ["a", "c"])
        try await macPush([.entry(try entry("b", removal: .retired)), .slotRemoved(entryID: id("b"))])
        await model.refresh() // publish confirms
        XCTAssertNil(model.decisionStatus(for: id("b")))
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertEqual(ids(model.queued), ["a", "c"])
    }

    func testPublishThatMatchesConfirmsBeforeAnyOutcome() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        try await macPush([.entry(try entry("b", removal: .retired)), .slotRemoved(entryID: id("b"))])
        await model.refresh()
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertEqual(ids(model.queued), ["a", "c"])
    }

    func testRejectionRollsBackAndSaysWhy() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        try await macAnswers(try await firstIntent(), applied: false, reason: IntentOutcome.reasonNotApplicable)
        await model.refresh()
        XCTAssertEqual(ids(model.queued), ["a", "b", "c"])
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertEqual(model.decisionStatus(for: id("b")), .failed(LibraryAppModel.rejectionText(IntentOutcome.reasonNotApplicable)))
        XCTAssertNil(model.undoableCompletion, "A rejected completion must not retain a dead Restore action")
        // The next decision clears the notice.
        await model.decide(.removeFromLarder, entryID: id("b"))
        XCTAssertEqual(model.decisionStatus(for: id("b")), .waiting)
    }

    func testReorderNamesMovedEntryAndFailedProvenanceRollsBack() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.reorder(afterEntryID: nil), entryID: id("c"))
        XCTAssertEqual(ids(model.queued), ["c", "a", "b"])
        XCTAssertEqual(model.decisionContent.queue.map(\.entryID.rawValue), ["a", "b", "c"])
        let intent = try await firstIntent()
        XCTAssertEqual(intent.action, .reorder(entryID: id("c"), afterEntryID: nil))
        await model.decide(.reorder(afterEntryID: id("a")), entryID: id("c"))
        let sent = try await intents()
        XCTAssertEqual(sent.count, 1)
        try await macAnswers(intent, applied: false, reason: IntentOutcome.reasonFailed)
        await model.refresh()
        XCTAssertEqual(ids(model.queued), ["a", "b", "c"])
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertEqual(model.decisionStatus(for: id("c")), .failed("The Mac could not apply it."))
    }

    func testAContradictingPublishDropsTheOptimisticState() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        try await macPush([.slot(try QueueSlot(entryID: id("b"), sortKey: 9))]) // the Mac did something else
        await model.refresh()
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertNil(model.decisionStatus(for: id("b")))
        XCTAssertEqual(ids(model.queued), ["a", "c", "b"])
    }

    /// An unanswered decision reverts after sixty seconds and stays queued; cancelling then only drops local
    /// tracking, whether the Mac never answered or answered late.
    func testUnansweredDecisionRevertsAfterSixtySecondsStaysQueuedAndCanBeCancelled() async throws {
        for lateAnswer in [false, true] {
            let label = lateAnswer ? "cancel after a late answer" : "cancel while pending on the Mac"
            freshFixture()
            try await seed()
            let model = makeModel()
            await model.refresh()
            await model.decide(.removeFromLarder, entryID: id("b"))
            clock.advance(59)
            await model.refresh()
            XCTAssertEqual(model.decisionStatus(for: id("b")), .waiting, "[\(label)]")
            XCTAssertEqual(ids(model.queued), ["a", "c"], "[\(label)]")

            clock.advance(2)
            await model.refresh()
            XCTAssertEqual(model.decisionStatus(for: id("b")), .pendingOnMac, "[\(label)]")
            XCTAssertTrue(LibraryDecisionStatus.pendingOnMac.text.hasPrefix("Pending on Mac"), "[\(label)]")
            XCTAssertEqual(ids(model.queued), ["a", "b", "c"], "[\(label)] the display reverts")
            XCTAssertEqual(model.decisionActions(for: try XCTUnwrap(model.queued.first { $0.id == id("b") })), [],
                           "[\(label)] no second decision on top of a pending one")
            let stillQueued = try await intents().count
            XCTAssertEqual(stillQueued, 1, "[\(label)]")

            if lateAnswer {
                // A late answer resumes the confirmed display.
                try await macAnswers(try await firstIntent(), applied: true)
                await model.refresh()
                XCTAssertEqual(model.decisionStatus(for: id("b")), .confirming, "[\(label)]")
                XCTAssertEqual(ids(model.queued), ["a", "c"], "[\(label)]")
            }

            // Cancelling only drops local tracking.
            model.cancelDecision(entryID: id("b"))
            XCTAssertNil(model.decisionStatus(for: id("b")), "[\(label)]")
            XCTAssertTrue(model.decisions.isEmpty, "[\(label)]")
            XCTAssertNil(model.undoableCompletion, "[\(label)] no restore affordance")
            XCTAssertEqual(ids(model.queued), ["a", "b", "c"], "[\(label)]")
        }
    }

    func testConfirmedCompletionRestoreRemainsDurableUntilMacRestoresEpisode() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        XCTAssertEqual(model.undoableCompletion, id("b"))
        try await macPush([.entry(try entry("b", removal: .retired)), .slotRemoved(entryID: id("b"))])
        await model.refresh()
        XCTAssertTrue(model.decisions.isEmpty)
        clock.advance(120)
        await model.refresh()
        XCTAssertEqual(model.undoableCompletion, id("b"), "Phone Restore has no invented ten-second deadline")
        try await macPush([.entry(try entry("b")), .slot(try QueueSlot(entryID: id("b"), sortKey: 1))])
        await model.refresh()
        XCTAssertNil(model.undoableCompletion, "Even with no pending decisions, a newer Restore removes the affordance")
    }

    func testCompletionConfirmationTimeoutClearsRolledBackRestoreAffordance() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        try await macAnswers(try await firstIntent(), applied: true)
        await model.refresh()
        XCTAssertEqual(model.undoableCompletion, id("b"))
        clock.advance(61)
        await model.refresh()
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertNil(model.undoableCompletion)
        XCTAssertEqual(ids(model.queued), ["a", "b", "c"])
    }

    func testOutcomesForOtherDevicesAreIgnored() async throws {
        try await seed()
        let model = makeModel()
        await model.refresh()
        await model.decide(.removeFromLarder, entryID: id("b"))
        let mine = try await firstIntent()
        let foreign = try LibraryIntent(id: mine.id, deviceID: "tablet", createdAt: clock.now, action: mine.action)
        try await macAnswers(foreign, applied: false)
        await model.refresh()
        XCTAssertEqual(model.decisionStatus(for: id("b")), .waiting)
    }
}
