import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

extension WiltedMacFeedRulesTests {
    // MARK: Done when 2: Apply, then Undo

    func testApplyChangesUndecidedAndAutomaticEpisodesAndLeavesManualAndStartedAlone() async throws {
        let fixture = try await makeFixture(mixed)
        let before = try await fixture.decisions()
        let queueBefore = try await fixture.queue()
        let ticketsBefore = try await fixture.store.workTickets()
        XCTAssertEqual(queueBefore.episodeIDs.map(\.rawValue), [fixture.id("d"), fixture.id("f"), fixture.id("h")])

        fixture.editor.preview()
        await fixture.editor.task?.value
        XCTAssertTrue(fixture.editor.canApply)
        fixture.editor.apply()
        await fixture.editor.task?.value
        XCTAssertNotNil(fixture.editor.undo)

        let after = try await fixture.decisions()
        func check(_ guid: String, _ decision: EpisodeDecision, _ source: EpisodeDecisionSource, _ rule: UUID?,
                   line: UInt = #line) {
            XCTAssertEqual(after[fixture.id(guid)]?.decision, decision, guid, line: line)
            XCTAssertEqual(after[fixture.id(guid)]?.source, source, guid, line: line)
            XCTAssertEqual(after[fixture.id(guid)]?.ruleID, rule, guid, line: line)
        }
        check("a", .keep, .rule, keepBonus)
        check("b", .skip, .rule, skipAds)
        check("c", .keep, .policy, nil)
        check("d", .skip, .rule, skipAds)
        check("e", .keep, .rule, keepBonus)
        for untouched in ["f", "g", "h"] {
            XCTAssertEqual(after[fixture.id(untouched)], before[fixture.id(untouched)], "\(untouched) is unchanged")
        }
        // d left the Larder; f and h stayed where they were; the new keeps follow in release order.
        let queueAfter = try await fixture.queue().episodeIDs.map(\.rawValue)
        XCTAssertEqual(queueAfter, ["f", "h", "a", "c", "e"].map(fixture.id))
        XCTAssertEqual(fixture.model.podcastQueueIDs, queueAfter)
        let ticketsAfter = try await fixture.store.workTickets()
        let added = ticketsAfter.filter { ticket in !ticketsBefore.contains { $0.kind == ticket.kind && $0.subjectID == ticket.subjectID } }
        XCTAssertEqual(
            added.map { "\($0.kind.rawValue) \($0.subjectID) \($0.state.rawValue)" },
            ["podcastPreparation \(fixture.id("d")) cancelled"],
            "Apply starts no download or preparation; skipping the kept Ad D only withdraws its place in the line"
        )
    }

    /// A change the listener got to between the preview and Apply is left alone, and the report counts
    /// what was written, not what the preview planned.
    func testApplyReportsOnlyTheChangesItWrote() async throws {
        let fixture = try await makeFixture(mixed)
        fixture.editor.preview()
        await fixture.editor.task?.value
        let planned = try XCTUnwrap(fixture.editor.plan?.counts.totalChanges)
        XCTAssertEqual(planned, 5)
        try await fixture.store.save(episodeDecision: EpisodeDecisionRecord(
            episodeID: try ItemID(rawValue: fixture.id("b")), decision: .keep, source: .manual,
            decidedAt: Timestamp(Date())
        ))
        fixture.editor.apply()
        await fixture.editor.task?.value
        XCTAssertEqual(fixture.editor.message, "Applied 4 changes.")
        let after = try await fixture.decisions()
        XCTAssertEqual(after[fixture.id("b")]?.source, .manual, "the newer choice stands")
    }

    /// The owner decides an episode after Apply has read the decisions but before it writes. The store
    /// refuses that Keep, so Apply neither counts it nor offers to undo it. "a" is planned as a rule Keep.
    func testApplyDoesNotCountOrUndoAKeepTheStoreRefusedAtCommit() async throws {
        let fixture = try await makeFixture(mixed)
        let a = try ItemID(rawValue: fixture.id("a"))
        let result = try await fixture.model.applyFeedRules(
            feedID: fixture.feedID.rawValue, rules: fixture.editor.rules, progress: { _, _ in },
            beforeWriteForTesting: {
                try? await fixture.store.save(episodeDecision: EpisodeDecisionRecord(
                    episodeID: a, decision: .skip, source: .manual, decidedAt: Timestamp(Date())
                ))
            }
        )
        XCTAssertEqual(result.counts.totalChanges, 4, "five were planned and one Keep was refused")
        XCTAssertEqual(result.counts.keeps, 1, "the refused Keep is not in the Keep count; only \"c\" is a plain Keep (\"e\" counts as a Skip-to-Keep)")
        let undo = try XCTUnwrap(result.undo)
        XCTAssertNil(undo.applied[a], "the refused Keep is not offered an Undo")
        XCTAssertNil(undo.prior[a])
        let after = try await fixture.decisions()
        XCTAssertEqual(after[fixture.id("a")]?.decision, .skip)
        XCTAssertEqual(after[fixture.id("a")]?.source, .manual, "the owner's decision stands")
    }

    /// The owner Keeps an episode after Apply has read the decisions but before it writes. The store
    /// refuses the rule Skip, so Apply neither counts it nor offers to undo it, and the owner's choice
    /// stands. "b" is planned as a rule Skip.
    func testApplyDoesNotCountOrUndoASkipTheStoreRefusedAtCommit() async throws {
        let fixture = try await makeFixture(mixed)
        let b = try ItemID(rawValue: fixture.id("b"))
        let result = try await fixture.model.applyFeedRules(
            feedID: fixture.feedID.rawValue, rules: fixture.editor.rules, progress: { _, _ in },
            beforeWriteForTesting: {
                try? await fixture.store.save(episodeDecision: EpisodeDecisionRecord(
                    episodeID: b, decision: .keep, source: .manual, decidedAt: Timestamp(Date())
                ))
            }
        )
        XCTAssertEqual(result.counts.totalChanges, 4, "five were planned and one Skip was refused")
        let undo = try XCTUnwrap(result.undo)
        XCTAssertNil(undo.applied[b], "the refused Skip is not offered an Undo")
        XCTAssertNil(undo.prior[b])
        let after = try await fixture.decisions()
        XCTAssertEqual(after[fixture.id("b")]?.decision, .keep)
        XCTAssertEqual(after[fixture.id("b")]?.source, .manual, "the owner's decision stands")
        let row = try XCTUnwrap(fixture.model.episodes.first { $0.id == b.rawValue })
        XCTAssertNil(row.removalKind, "it was not retired")
    }

    /// Playback begins after Apply's last check and before its write. A skip would delete the audio,
    /// so the episode is left as it was. "b" is planned as a rule Skip.
    func testApplyDoesNotSkipAnEpisodeThatStartedPlayingDuringTheCommit() async throws {
        let fixture = try await makeFixture(mixed)
        let b = try ItemID(rawValue: fixture.id("b"))
        let before = try await fixture.decisions()
        let result = try await fixture.model.applyFeedRules(
            feedID: fixture.feedID.rawValue, rules: fixture.editor.rules, progress: { _, _ in },
            beforeWriteForTesting: { fixture.model.currentPodcastEpisodeID = b.rawValue }
        )
        XCTAssertEqual(result.counts.totalChanges, 4, "the skip that was left alone is not counted")
        let undo = try XCTUnwrap(result.undo)
        XCTAssertNil(undo.applied[b])
        let after = try await fixture.decisions()
        XCTAssertEqual(after[fixture.id("b")], before[fixture.id("b")], "its decision is unchanged")
        let row = try XCTUnwrap(fixture.model.episodes.first { $0.id == b.rawValue })
        XCTAssertNil(row.removalKind, "it was not retired")
    }

    /// Play Now and a playlist load the audio before saving anything: no queue marker, position or
    /// finished record exists yet. The player holds "b", so Apply must still leave it alone.
    func testApplyDoesNotSkipAnEpisodeTheLivePlayerHasLoadedBeforeAnythingWasSaved() async throws {
        let fixture = try await makeFixture(mixed)
        let b = try ItemID(rawValue: fixture.id("b"))
        let controller = PlaybackController(store: fixture.store, backend: WiltedFixturePlaybackBackend(), deviceID: "fixture")
        let revision = try AudioRevision(
            itemID: b, revisionID: RevisionID(rawValue: "live-player"), durationSeconds: 60, byteCount: 1,
            contentHash: "sha256:\(String(repeating: "b", count: 64))", mediaType: "audio/mp4",
            createdAt: Timestamp(Date()), schemaVersion: 1)
        let result = try await fixture.model.applyFeedRules(
            feedID: fixture.feedID.rawValue, rules: fixture.editor.rules, progress: { _, _ in },
            beforeWriteForTesting: {
                fixture.model.playback = controller
                try? await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/live-player.m4a"))
            }
        )
        XCTAssertNil(try XCTUnwrap(result.undo).applied[b], "the skip that was left alone is not offered an Undo")
        let row = try XCTUnwrap(fixture.model.episodes.first { $0.id == b.rawValue })
        XCTAssertNil(row.removalKind, "it was not retired")
        await fixture.model.close()
    }

    func testReplacingChangesCountsEachWrittenAdmissionByKind() throws {
        var planned = FeedRulesCounts()
        planned.keeps = 3
        planned.skips = 2
        planned.keepToSkip = 1
        planned.protectedManual = 4
        let rule = UUID()
        func admission(_ decision: EpisodeDecision, was prior: EpisodeDecision?) throws -> FeedRulesAdmission {
            let id = try ItemID.derivePodcastEpisode(
                feedURL: URL(string: "https://x.example.test/f.xml")!, rssGUID: UUID().uuidString,
                enclosureURL: URL(string: "https://media.example.test/\(UUID().uuidString).mp3")!
            )
            return FeedRulesAdmission(
                episodeID: id.rawValue, decision: decision, source: .rule, ruleID: rule,
                expected: try prior.map {
                    EpisodeDecisionRecord(episodeID: id, decision: $0, source: .rule, ruleID: rule, decidedAt: Timestamp(Date()))
                }
            )
        }
        let counts = planned.replacingChanges(withApplied: [
            try admission(.keep, was: nil), try admission(.skip, was: .keep), try admission(.keep, was: .skip),
        ])
        XCTAssertEqual(counts.keeps, 1)
        XCTAssertEqual(counts.skips, 0)
        XCTAssertEqual(counts.keepToSkip, 1)
        XCTAssertEqual(counts.skipToKeep, 1)
        XCTAssertEqual(counts.protectedManual, 4, "what is left alone is carried over")
        XCTAssertEqual(counts.totalChanges, 3)
    }

    // MARK: Apply's Keeps are automatic Keeps (4.2b)

    private var downloadAndPrepare: FeedAutomationPolicy {
        FeedAutomationPolicy(autoKeep: .on, autoDownload: .on, autoPrepare: .on)
    }

    /// No transfer can start, so every download an Apply issues stays not yet started.
    private func applyRules(_ fixture: Fixture) async {
        fixture.model.podcastDownloadCoordinator = nil
        fixture.editor.preview()
        await fixture.editor.task?.value
        fixture.editor.apply()
        await fixture.editor.task?.value
    }

    private func tickets(_ fixture: Fixture, _ kind: WorkTicketKind) async throws -> [WorkTicket] {
        try await fixture.store.workTickets().filter { $0.kind == kind }.sorted { $0.subjectID < $1.subjectID }
    }

    /// Ticket writes the model makes in the background settle shortly after the call.
    private func eventually(_ what: String, line: UInt = #line, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<300 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(what, line: line)
    }

    func testApplyKeepsIssueOneDownloadAndOnePreparationEachWhenTheFeedPolicyCallsForThemAndNoneWhenOff() async throws {
        let on = try await makeFixture(mixed, policy: downloadAndPrepare)
        await applyRules(on)
        let newlyKept = ["a", "c", "e"].map(on.id).sorted()
        let downloads = try await tickets(on, .podcastDownload)
        XCTAssertEqual(downloads.map(\.subjectID), newlyKept, "one download ticket per newly kept episode")
        XCTAssertTrue(downloads.allSatisfy { $0.state == .pending })
        let preparations = try await tickets(on, .podcastPreparation).filter { $0.state == .pending }
        XCTAssertEqual(preparations.map(\.subjectID), newlyKept, "one preparation ticket per newly kept episode")
        let claimed = try await on.store.downloads()
        XCTAssertEqual(claimed.map(\.episodeID.rawValue).sorted(), newlyKept, "the store claim 3.1 takes")
        for ticket in preparations {
            XCTAssertEqual(on.model.preparationRequestSequences[ticket.subjectID], ticket.requestSequence, "adopted, as 3.1 does")
        }

        let off = try await makeFixture(mixed, policy: FeedAutomationPolicy(autoKeep: .on, autoDownload: .off, autoPrepare: .on))
        await applyRules(off)
        let offDownloads = try await tickets(off, .podcastDownload)
        let offPreparations = try await tickets(off, .podcastPreparation).filter { $0.state == .pending }
        let offClaims = try await off.store.downloads()
        XCTAssertTrue(offDownloads.isEmpty)
        XCTAssertTrue(offPreparations.isEmpty)
        XCTAssertTrue(offClaims.isEmpty)
        let offQueue = try await off.queue().episodeIDs.map(\.rawValue)
        XCTAssertEqual(offQueue, ["f", "h", "a", "c", "e"].map(off.id), "the Keeps still happened")
    }

    func testUndoWithdrawsTheNotYetStartedTicketsAndLeavesAStartedDownloadAlone() async throws {
        let fixture = try await makeFixture(mixed, policy: downloadAndPrepare)
        await applyRules(fixture)
        // Episode c's transfer has begun; a and e are still waiting.
        await fixture.model.recordWorkTicketTransition(kind: .podcastDownload, subjectID: fixture.id("c"), state: .running)

        fixture.editor.undoLastApply()
        await fixture.editor.task?.value

        let downloads = try await tickets(fixture, .podcastDownload)
        XCTAssertEqual(downloads.map { "\($0.subjectID) \($0.state.rawValue)" }.sorted(),
                       [("a", "cancelled"), ("c", "running"), ("e", "cancelled")].map { "\(fixture.id($0.0)) \($0.1)" }.sorted())
        try await eventually("the preparation requests are withdrawn") {
            let open = try await self.tickets(fixture, .podcastPreparation).filter { !$0.state.isTerminal }
            return open.isEmpty
        }
        for guid in ["a", "c", "e"] {
            XCTAssertNil(fixture.model.preparationRequestSequences[fixture.id(guid)], guid)
        }
        let claims = try await fixture.store.downloads()
        XCTAssertEqual(claims.first { $0.episodeID == fixture.ids["a"] }?.status, .cancelled, "the waiting claim is released")
    }

    func testUndoOfAnApplySkipRequestsThePreparationApplyWithdrew() async throws {
        let fixture = try await makeFixture(mixed, policy: downloadAndPrepare)
        let d = fixture.id("d")
        fixture.model.registerPreparationRequest(for: d)
        try await eventually("d holds a pending preparation ticket") {
            try await self.tickets(fixture, .podcastPreparation).contains { $0.subjectID == d && $0.state == .pending }
        }
        let before = try XCTUnwrap(fixture.model.preparationRequestSequences[d])
        await applyRules(fixture)
        try await eventually("Apply withdrew d's request") {
            try await self.tickets(fixture, .podcastPreparation).contains { $0.subjectID == d && $0.state == .cancelled }
        }
        XCTAssertNil(fixture.model.preparationRequestSequences[d])

        fixture.editor.undoLastApply()
        await fixture.editor.task?.value

        try await eventually("Undo asked for d's preparation again") {
            try await self.tickets(fixture, .podcastPreparation).contains { $0.subjectID == d && $0.state == .pending }
        }
        let again = try XCTUnwrap(fixture.model.preparationRequestSequences[d])
        XCTAssertGreaterThan(again, before)
        let record = try await fixture.decisions()[d]
        XCTAssertEqual(record?.decision, .keep)
        let bTickets = try await tickets(fixture, .podcastPreparation).filter { $0.subjectID == fixture.id("b") }
        XCTAssertTrue(bTickets.isEmpty, "an episode that held no request is not given one")
    }

    func testAnAutomaticKeepThatIsPlayingIsNeverSkipped() async throws {
        let fixture = try await makeFixture(mixed)
        fixture.model.currentPodcastEpisodeID = fixture.id("d")
        fixture.editor.preview()
        await fixture.editor.task?.value
        XCTAssertEqual(fixture.editor.plan?.rows.first { $0.title == "Ad D" }?.outcome, .heldStarted)
        fixture.editor.apply()
        await fixture.editor.task?.value
        let record = try await fixture.decisions()[fixture.id("d")]
        XCTAssertEqual(record?.decision, .keep)
        XCTAssertEqual(record?.source, .policy)
        let hoisted3 = try await fixture.queue()
        XCTAssertTrue(hoisted3.episodeIDs.contains(fixture.ids["d"]!))
    }

    func testUndoRestoresTheDecisionRecordsAndTheQueueExactly() async throws {
        let fixture = try await makeFixture(mixed)
        let decisionsBefore = try await fixture.decisions()
        let queueBefore = try await fixture.queue()

        fixture.editor.preview()
        await fixture.editor.task?.value
        fixture.editor.apply()
        await fixture.editor.task?.value
        let applied = try await fixture.decisions()
        XCTAssertNotEqual(applied, decisionsBefore, "the control: Apply did change the records")
        let hoisted4 = try await fixture.queue()
        XCTAssertNotEqual(hoisted4, queueBefore)

        fixture.editor.undoLastApply()
        await fixture.editor.task?.value

        let hoisted5 = try await fixture.decisions()
        XCTAssertEqual(hoisted5, decisionsBefore)
        let hoisted6 = try await fixture.queue()
        XCTAssertEqual(hoisted6, queueBefore, "ids, order and the current episode")
        for guid in ["a", "b", "c"] {
            let record = try await fixture.store.episodeDecision(for: fixture.ids[guid]!)
            XCTAssertNil(record, "\(guid) was undecided and is undecided again")
        }
        XCTAssertEqual(fixture.model.podcastQueueIDs, queueBefore.episodeIDs.map(\.rawValue))
        XCTAssertNil(fixture.editor.undo)
    }

    func testUndoLeavesAnEpisodeTheListenerDecidedAboutSinceApply() async throws {
        let fixture = try await makeFixture(mixed)
        fixture.editor.preview()
        await fixture.editor.task?.value
        fixture.editor.apply()
        await fixture.editor.task?.value
        let manual = EpisodeDecisionRecord(
            episodeID: fixture.ids["b"]!, decision: .keep, source: .manual, decidedAt: Timestamp(Date())
        )
        try await fixture.store.save(episodeDecision: manual)

        fixture.editor.undoLastApply()
        await fixture.editor.task?.value

        let after = try await fixture.decisions()
        XCTAssertEqual(after[fixture.id("b")], manual, "the listener's choice outlives Undo")
        XCTAssertNil(after[fixture.id("a")], "the rest is restored")
    }

    func testApplyRespectsTheKeptLimit() async throws {
        let specs = [
            Spec(guid: "k", title: "Kept K", day: 0, seed: .manualKeep),
            Spec(guid: "x1", title: "Plain 1", day: 1), Spec(guid: "x2", title: "Plain 2", day: 2),
            Spec(guid: "x3", title: "Plain 3", day: 3), Spec(guid: "x4", title: "Plain 4", day: 4),
        ]
        let fixture = try await makeFixture(
            specs, rules: EpisodeMatchRules(),
            policy: FeedAutomationPolicy(autoKeep: .on, autoDownload: .off, autoPrepare: .off, keptLimit: .explicit(3))
        )
        fixture.editor.preview()
        await fixture.editor.task?.value
        XCTAssertEqual(fixture.editor.plan?.counts.keeps, 2)
        XCTAssertEqual(fixture.editor.plan?.counts.waiting, 2)
        fixture.editor.apply()
        await fixture.editor.task?.value

        let hoisted7 = try await fixture.queue()
        XCTAssertEqual(hoisted7.episodeIDs.map(\.rawValue), ["k", "x1", "x2"].map(fixture.id))
        for waiting in ["x3", "x4"] {
            let record = try await fixture.store.episodeDecision(for: fixture.ids[waiting]!)
            XCTAssertNil(record, "\(waiting) waits for a place; the limit never removes")
        }
    }

    func testADecisionMadeWhileApplyIsEvaluatingIsNotOverwritten() async throws {
        let fixture = try await makeFixture(mixed)
        let store = fixture.store
        let target = try XCTUnwrap(fixture.ids["b"])
        let manual = EpisodeDecisionRecord(episodeID: target, decision: .keep, source: .manual, decidedAt: Timestamp(Date()))
        fixture.editor.stepHookForTesting = { done in
            if done == 8 { try? await store.save(episodeDecision: manual) }
        }
        fixture.editor.preview()
        await fixture.editor.task?.value
        fixture.editor.apply()
        await fixture.editor.task?.value
        let record = try await fixture.store.episodeDecision(for: target)
        XCTAssertEqual(record, manual, "Ad B would have been skipped by a rule, but the listener kept it")
    }

    // MARK: Off the main actor, counted progress, cancellation

    func testEvaluationRunsOffTheMainActorWithCountedProgress() async throws {
        let fixture = try await makeFixture(mixed)
        let recorder = StepRecorder()
        var reported: [[Int]] = []
        let plan = try await fixture.model.previewFeedRules(
            feedID: fixture.feed, rules: rules,
            progress: { done, total in reported.append([done, total]) },
            stepHook: { done in recorder.record(done: done, onMain: Self.isMainThread()) }
        )
        XCTAssertEqual(plan.rows.count, 8)
        XCTAssertEqual(reported, (1...8).map { [$0, 8] }, "one count per episode, against a fixed total")
        XCTAssertEqual(recorder.done, Array(1...8))
        XCTAssertEqual(recorder.onMain, Array(repeating: false, count: 8), "no step ran on the main thread")
    }

    func testCancellingAPreviewLeavesEverythingUnchanged() async throws {
        let fixture = try await makeFixture(mixed)
        let (decisions, queue) = (try await fixture.decisions(), try await fixture.queue())
        let editor = fixture.editor
        editor.stepHookForTesting = { done in
            if done == 3 { await MainActor.run { editor.cancel() } }
        }
        editor.preview()
        XCTAssertTrue(editor.isBusy)
        await editor.task?.value

        XCTAssertNil(editor.plan, "a cancelled evaluation yields no preview")
        XCTAssertFalse(editor.isBusy)
        XCTAssertNil(editor.progress)
        XCTAssertEqual(editor.message, "Cancelled. Nothing was changed.")
        let hoisted8 = try await fixture.decisions()
        XCTAssertEqual(hoisted8, decisions)
        let hoisted9 = try await fixture.queue()
        XCTAssertEqual(hoisted9, queue)
    }

    func testCancellingAnApplyDuringEvaluationWritesNothing() async throws {
        let fixture = try await makeFixture(mixed)
        let (decisions, queue) = (try await fixture.decisions(), try await fixture.queue())
        let box = TaskBox()
        let task = Task { [model = fixture.model, feed = fixture.feed, rules] in
            try await model.applyFeedRules(
                feedID: feed, rules: rules, progress: { _, _ in },
                stepHook: { done in if done == 4 { box.cancel() } }
            )
        }
        box.task = task
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }

        let hoisted10 = try await fixture.decisions()
        XCTAssertEqual(hoisted10, decisions)
        let hoisted11 = try await fixture.queue()
        XCTAssertEqual(hoisted11, queue)
        XCTAssertEqual(fixture.model.podcastQueueIDs, queue.episodeIDs.map(\.rawValue))
    }

    // MARK: Editing and validation

    func testAddReorderEnableAndDeleteRulesSurviveARelaunch() async throws {
        let fixture = try await makeFixture([Spec(guid: "a", title: "Bonus A", day: 1)], rules: EpisodeMatchRules())
        let editor = fixture.editor
        let first = editor.addRule()
        editor.update(first) { $0.include = "alpha"; $0.action = .skip; $0.field = .notes }
        let second = editor.addRule()
        editor.update(second) { $0.include = "beta"; $0.exclude = "beta two" }
        let third = editor.addRule()
        editor.update(third) { $0.include = "gamma" }
        editor.move(third, by: -2)
        editor.update(second) { $0.isEnabled = false }
        editor.delete(first)
        await fixture.board.settle()

        let saved = try await fixture.store.episodeMatchRules(for: fixture.feedID)
        XCTAssertEqual(saved.rules.map(\.includePattern), ["gamma", "beta"])
        XCTAssertEqual(saved.rules.map(\.isEnabled), [true, false])
        XCTAssertEqual(saved.rules.map(\.excludePattern), [nil, "beta two"], "a blank exception is stored as none")
        XCTAssertEqual(saved.rules.map(\.id), [third, second])

        await fixture.model.close()
        let relaunched = try await relaunch(fixture)
        let board = WiltedMacFeedPolicyBoard(model: relaunched)
        await board.reload()
        let reloaded = board.rulesEditor(for: fixture.feed)
        reloaded.loadIfNeeded()
        XCTAssertEqual(reloaded.drafts.map(\.include), ["gamma", "beta"])
        XCTAssertEqual(reloaded.drafts.map(\.isEnabled), [true, false])
        XCTAssertEqual(reloaded.ruleCount, 2)
    }

    func testInvalidRulesShowInlineErrorsKeepTheirTextAndAreNotSaved() async throws {
        let fixture = try await makeFixture([Spec(guid: "a", title: "Bonus A", day: 1)], rules: rules)
        let editor = fixture.editor
        let id = editor.addRule()
        let empty = try XCTUnwrap(editor.drafts.last)
        XCTAssertNotNil(editor.problems(for: empty).include, "an empty pattern would match everything")

        editor.update(id) { $0.include = "(" }
        var draft = try XCTUnwrap(editor.drafts.last)
        XCTAssertEqual(draft.include, "(", "the text stays on screen")
        XCTAssertEqual(editor.problems(for: draft).include, "This is not a valid pattern. Check brackets and escapes.")
        XCTAssertNil(editor.problems(for: draft).exclude)
        XCTAssertTrue(editor.hasProblems)
        XCTAssertFalse(editor.canRun)
        XCTAssertFalse(editor.canApply)
        editor.preview()
        XCTAssertNil(editor.task, "a preview is refused while a rule has an error")

        editor.update(id) { $0.include = "fine"; $0.exclude = "[" }
        draft = try XCTUnwrap(editor.drafts.last)
        XCTAssertNil(editor.problems(for: draft).include)
        XCTAssertNotNil(editor.problems(for: draft).exclude)
        editor.update(id) { $0.include = String(repeating: "a", count: EpisodeMatchRules.maximumPatternLength + 1); $0.exclude = "" }
        draft = try XCTUnwrap(editor.drafts.last)
        XCTAssertEqual(editor.problems(for: draft).include, "Use at most \(EpisodeMatchRules.maximumPatternLength) characters.")

        await fixture.board.settle()
        let stored = try await fixture.store.episodeMatchRules(for: fixture.feedID)
        XCTAssertEqual(stored, rules, "nothing invalid reached the store")

        editor.update(id) { $0.include = "fixed" }
        XCTAssertFalse(editor.hasProblems)
        await fixture.board.settle()
        let fixed = try await fixture.store.episodeMatchRules(for: fixture.feedID)
        XCTAssertEqual(fixed.rules.map(\.includePattern), ["^Ad", "^Bonus", "fixed"])
    }

    // MARK: Hosted sheet, accessibility, minimum and wide sizes

    func testRulesSheetShowsEditorErrorsPreviewAndSeparateCountsAtTheWideSize() async throws {
        let fixture = try await makeFixture(mixed)
        fixture.editor.loadIfNeeded()
        let subscription = try XCTUnwrap(fixture.model.subscriptions.first)
        let sheet = WiltedMacFeedRulesView(
            editor: fixture.editor, subscription: subscription, resolved: fixture.board.resolved(for: fixture.feed)
        )
        // The title-editor test reads this sheet's text at the minimum and the wide size, so the
        // counts are asserted from the plan and the wide sheet is read once for their wording.
        let wide = CGSize(width: 1_100, height: 900)
        let host = WiltedMacRulesSheetCapture.host(sheet, size: wide)
        await fixture.editor.task?.value  // the preview the sheet runs as it opens
        let counts = try XCTUnwrap(fixture.editor.plan).counts
        XCTAssertEqual([counts.keeps, counts.skips], [2, 1], "to keep, to skip")
        XCTAssertEqual([counts.keepToSkip, counts.skipToKeep], [1, 1], "Keep to Skip, Skip to Keep")
        XCTAssertEqual([counts.protectedManual, counts.heldStarted], [2, 1], "yours, started")
        let shown = try WiltedMacRulesSheetCapture.text(host, name: "rules-sheet-\(Int(wide.width))", in: self)
        for text in ["Match rules for Rules Feed", "Add rule", "Apply to existing", "Undecided episodes", "Automatic decisions"] {
            XCTAssertTrue(shown.contains(text), "\(text) at \(wide): \(shown)")
        }
        XCTAssertTrue(shown.contains("2 to keep, 1 to skip"), "\(wide): \(shown)")
        XCTAssertTrue(shown.contains("1 Keep to Skip, 1 Skip to Keep"), "\(wide): \(shown)")
        XCTAssertTrue(shown.contains("2 yours, 1 started"), "\(wide): \(shown)")

        let bad = fixture.editor.addRule()
        fixture.editor.update(bad) { $0.include = "(" }
        let invalid = try WiltedMacRulesSheetCapture.text(host, name: "rules-invalid-warning", in: self)
        XCTAssertTrue(invalid.contains("not a valid pattern"), invalid)
        XCTAssertTrue(invalid.contains("Fix the rules marked below"), invalid)
        XCTAssertTrue(invalid.contains("Results appear when every rule is valid"), invalid)

        fixture.editor.update(bad) { $0.include = "valid" }
        XCTAssertFalse(fixture.editor.hasProblems)
        let corrected = try WiltedMacRulesSheetCapture.text(host, name: "rules-warning-cleared", in: self)
        XCTAssertFalse(corrected.contains("Fix the rules marked below"), corrected)
        await fixture.editor.task?.value
    }

    func testRulesSheetSaysSoWhenAutoKeepIsOffAndShowSettingsOpensIt() async throws {
        let fixture = try await makeFixture(mixed, policy: FeedAutomationPolicy(autoKeep: .off))
        fixture.editor.loadIfNeeded()
        let subscription = try XCTUnwrap(fixture.model.subscriptions.first)
        let rulesSheet = try WiltedMacRulesSheetCapture.text(
            WiltedMacFeedRulesView(
                editor: fixture.editor, subscription: subscription, resolved: fixture.board.resolved(for: fixture.feed)
            ),
            size: CGSize(width: WiltedMacFeedRulesView.width, height: WiltedMacFeedRulesView.height),
            name: "rules-auto-keep-off", in: self
        )
        XCTAssertTrue(rulesSheet.contains("Auto keep is Off"), rulesSheet)
        await fixture.editor.task?.value

        let settings = try WiltedMacRulesSheetCapture.text(
            WiltedMacShowSettingsView(model: fixture.model, board: fixture.board, subscription: subscription),
            size: CGSize(width: 900, height: 1_500), columns: false,
            name: "feed-settings-full-count", in: self
        )
        XCTAssertTrue(settings.contains("Match rules"), settings)
        XCTAssertTrue(settings.contains("2 rules"), settings)
    }

    func testEveryNewControlCarriesAnAccessibilityLabel() throws {
        let source = try ["WiltedMacFeedRulesView.swift", "WiltedMacFeedRulesPreviewView.swift"]
            .map { try WiltedMacHeadless.viewSource($0) }.joined(separator: "\n")
        let controls = ["Picker(", "TextField(", "Stepper(", "Button(", "Toggle(", "Menu("].reduce(0) {
            $0 + WiltedMacHeadless.occurrences(of: $1, in: source)
        } - WiltedMacHeadless.occurrences(of: "iconButton(", in: source)  // the three icon buttons share one labelled helper
        XCTAssertGreaterThan(controls, 8)
        XCTAssertGreaterThanOrEqual(WiltedMacHeadless.occurrences(of: ".accessibilityLabel(", in: source), controls)
        for label in [
            "Add a match rule for", "Apply match rules to existing episodes of", "Close match rules for",
            "Cancel checking rules for", "Undo applied match rules for",
            "Rule \\(number) enabled for", "Rule \\(number) action for", "Rule \\(number) pattern to match for",
            "Rule \\(number) exception pattern for",
        ] {
            XCTAssertTrue(source.contains(label), label)
        }
        XCTAssertTrue(source.contains("\"Edit match rules for \\(subscription.title)\""))
        let settings = try WiltedMacHeadless.viewSource("WiltedMacShowSettingsView.swift")
        XCTAssertTrue(settings.contains("WiltedMacFeedRulesEntry("), "the Show settings page opens the rules sheet")
    }

}
