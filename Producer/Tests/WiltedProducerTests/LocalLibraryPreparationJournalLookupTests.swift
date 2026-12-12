import Foundation
import SwiftData
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Local library preparation journal lookup")
struct LocalLibraryPreparationJournalLookupTests {
    private static let historyCount = 7_000

    @Test func exactEventUpsertReadsOnlyTheNamedRowAndPreservesHistory() async throws {
        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-preparation-lookup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try LocalLibraryStore(url: url)
        let sameRequest = "synthetic-shared-request"
        let siblingID = "synthetic-shared-terminal"
        let preservedHistory = try Self.entry(
            id: "history-0000", itemID: "history-item-0000", requestID: "history-request-0000", at: 1_700_000_000
        )

        try Self.seedHistory(in: store.container, preserving: preservedHistory, sameRequest: sameRequest, siblingID: siblingID)

        let inserted = try Self.entry(
            id: "synthetic-target-terminal", itemID: "inserted-item", requestID: sameRequest, at: 1_700_010_000
        )
        let readsBeforeInsert = await store.preparationJournalLookupRowsRead
        try await store.record(preparation: inserted)
        #expect(await store.preparationJournalLookupRowsRead - readsBeforeInsert == 0)
        let sharedAfterInsert = try await store.preparationJournal(for: sameRequest)
        #expect(sharedAfterInsert.map(\.id).sorted() == [inserted.id, siblingID].sorted())

        let updated = try Self.entry(
            id: inserted.id, itemID: "updated-item", requestID: "synthetic-updated-request", at: 1_700_020_000
        )
        let readsBeforeUpdate = await store.preparationJournalLookupRowsRead
        try await store.record(preparation: updated)
        #expect(await store.preparationJournalLookupRowsRead - readsBeforeUpdate == 1)
        let updatedRows = try await store.preparationJournal(for: updated.requestID)
        #expect(updatedRows == [updated])
        #expect(try await store.preparationJournal(for: sameRequest).map(\.id) == [siblingID])

        let reopened = try LocalLibraryStore(url: url)
        #expect(try await reopened.preparationJournal(for: preservedHistory.requestID) == [preservedHistory])
        #expect(try await reopened.preparationJournal(for: updated.requestID) == [updated])
        #expect(try await reopened.preparationJournal(for: sameRequest).map(\.id) == [siblingID])
    }

    @Test func displayedPreparationRunsBoundRowsBeforeLoadingSelectedRunDetails() async throws {
        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-preparation-display-bound-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        try Self.seedHistory(in: store.container, preserving: Self.entry(
            id: "history-0000", itemID: "history-item-0000", requestID: "history-request-0000", at: 1_700_000_000
        ), sameRequest: "synthetic-shared-request", siblingID: "synthetic-shared-terminal")

        let malformedEntry = try Self.entry(
            id: "synthetic-malformed-newest", itemID: "synthetic-malformed-item",
            requestID: "synthetic-malformed-request", at: 1_700_020_000
        )
        let malformed = try LocalLibrarySchemaV3Models.PreparationRecord(malformedEntry)
        malformed.statusData = Data("{".utf8)
        let context = ModelContext(store.container)
        context.insert(malformed)
        try context.save()

        let rowsBefore = await store.preparationRunRowsRead
        let decodesBefore = await store.preparationJournalDecodeAttemptCount
        let runs = try await store.preparationRuns()
        let rowsRead = await store.preparationRunRowsRead - rowsBefore
        let decodedStatuses = await store.preparationJournalDecodeAttemptCount - decodesBefore
        let largestPage = await store.preparationRunMaximumBatchRows

        #expect(runs.count == 200)
        #expect(runs.first?.requestID == "history-request-6999")
        #expect(runs.last?.requestID == "history-request-6800")
        #expect(rowsRead <= 512, "Only a candidate page and selected detail rows should be materialized")
        #expect(decodedStatuses <= 512, "Malformed and unselected history should not trigger full-history decoding")
        #expect(largestPage <= 256)

        let uncapped = try await store.preparationRuns(limit: Int.max)
        #expect(uncapped.count == Self.historyCount, "Correctness callers retain every valid run")
    }

    @Test func sameDecodedTimestampAcrossPageBoundaryUsesDeterministicEventOrder() async throws {
        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-preparation-time-tie-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let context = ModelContext(store.container)
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        for index in 0..<256 {
            let rawDate = base.addingTimeInterval(0.1234 - Double(index) * 0.000001)
            try Self.insert(id: "a-run-event-\(index)", itemID: "tie-item-a", requestID: "a-run",
                at: rawDate, in: context)
        }
        let olderRawDate = base.addingTimeInterval(0.12305)
        try Self.insert(id: "z-run-event", itemID: "tie-item-z", requestID: "z-run",
            at: olderRawDate, in: context)
        try Self.insert(id: "zz-older-run-event", itemID: "tie-item-older", requestID: "zz-older-run",
            at: base.addingTimeInterval(0.121), in: context)
        try context.save()

        let newestA = try JSONEncoder().encode(Timestamp(base.addingTimeInterval(0.1234)))
        let newestZ = try JSONEncoder().encode(Timestamp(olderRawDate))
        #expect(newestA == newestZ, "Raw dates differ but serialized status timestamps tie")
        let selected = try await store.preparationRuns(limit: 1)
        #expect(selected.map(\.requestID) == ["z-run"])
        #expect(await store.preparationRunMaximumBatchRows <= 256)
    }

    /// One dense waiting-queue handoff: the newest 200 generation-qualified
    /// runs of a deep journal, selected over many 256-row batch boundaries in
    /// both phases, with the selection boundary's timestamp tie resolved by
    /// the journal's deterministic same-time comparator.
    ///
    /// Time only `preparationRuns(limit: 200)` for comparisons between builds.
    /// Only the results and read bounds are asserted. The default size is
    /// 205 runs with 27 beats each. For a longer history,
    /// the test-only `WILTED_JOURNAL_LOOKUP_SCALE=44k` option seeds 1,630
    /// runs x 27 beats (44,010 rows) offline for the same comparison.
    @Test func queueHandoffProjectionReadsDenseJournalsInBoundedNativeBatches() async throws {
        let scaled = ProcessInfo.processInfo.environment["WILTED_JOURNAL_LOOKUP_SCALE"] == "44k"
        let runCount = scaled ? 1_630 : 205
        let beatsPerRun = 27
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-preparation-handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let context = ModelContext(store.container)

        func beatID(_ run: Int, _ beat: Int) -> String {
            "run-\(run)|generation-\(run + 1)-\(1 + run % 3)|beat#\(beat + 1)"
        }

        for run in 0..<runCount {
            let attempt = try PreparationAttemptIdentity(requestSequence: run + 1, attemptCount: 1 + run % 3)
            for beat in 0..<beatsPerRun {
                // The first excluded run's newest beat ties the 200th-newest
                // run's, and the tied pair straddles the 256-row batch
                // boundary: selection there must follow the comparator, not
                // scan order.
                let tied = run == runCount - 201 && beat == beatsPerRun - 1
                let at = base.addingTimeInterval(TimeInterval((tied ? runCount - 200 : run) * 60 + beat))
                try Self.insertQualified(
                    id: beatID(run, beat), itemID: "handoff-item-\(run)",
                    requestID: "run-\(run)", attempt: attempt, at: at, in: context)
            }
        }
        // A malformed newest row and a forced-redownload marker are skipped
        // without disturbing the projection.
        let newest = base.addingTimeInterval(TimeInterval(runCount * 60 + 60))
        let malformed = try LocalLibrarySchemaV3Models.PreparationRecord(Self.entry(
            id: "handoff-malformed-newest", itemID: "handoff-malformed-item",
            requestID: "handoff-malformed-request", at: newest.timeIntervalSince1970
        ))
        malformed.statusData = Data("{".utf8)
        context.insert(malformed)
        let markerRequestID = LocalLibraryStore.forcedRedownloadRequestPrefix + "handoff-marker-item"
        try Self.insertQualified(
            id: markerRequestID + "|marker", itemID: "handoff-marker-item",
            requestID: markerRequestID, attempt: nil, at: newest.addingTimeInterval(1), in: context)
        try context.save()

        let rowsBefore = await store.preparationRunRowsRead
        let decodesBefore = await store.preparationJournalDecodeAttemptCount

        let clock = ContinuousClock()
        let timedStart = clock.now
        let runs = try await store.preparationRuns(limit: 200)
        let elapsed = clock.now - timedStart

        let rowsRead = await store.preparationRunRowsRead - rowsBefore
        let decodedStatuses = await store.preparationJournalDecodeAttemptCount - decodesBefore
        let largestBatch = await store.preparationRunMaximumBatchRows

        // The complete projection: the newest 200 runs in exact order, the
        // boundary tie won by the newer identity, and every older run
        // (including the tied loser) excluded.
        #expect(runs.count == 200)
        #expect(runs.map(\.requestID) == (0..<200).map { "run-\(runCount - 1 - $0)" })
        #expect(runs.allSatisfy { $0.entries.count == beatsPerRun })
        #expect(runs.allSatisfy { $0.stage == .extracting && !$0.isTerminal })
        #expect(runs.first?.id == "run-\(runCount - 1)|generation-\(runCount)-\(1 + (runCount - 1) % 3)")
        let byRequestID = Dictionary(uniqueKeysWithValues: runs.map { ($0.requestID, $0) })
        #expect(byRequestID["run-\(runCount - 201)"] == nil)
        for run in (runCount - 200)..<runCount {
            guard let summary = byRequestID["run-\(run)"] else { continue }
            #expect(summary.entries.map(\.id) == (0..<beatsPerRun).map { beatID(run, $0) })
            #expect(summary.entries.allSatisfy { $0.itemID.rawValue == "handoff-item-\(run)" })
            #expect(summary.startedAt == Timestamp(base.addingTimeInterval(TimeInterval(run * 60))))
            #expect(summary.updatedAt == Timestamp(base.addingTimeInterval(TimeInterval(run * 60 + 26))))
        }
        // Bounded reads: the dense unselected history is never decoded (only
        // the selected attempts' events plus the malformed newest row and the
        // tied-but-excluded boundary row), and neither phase materializes a
        // batch larger than the original 256-row page.
        #expect(decodedStatuses == beatsPerRun * 200 + 2)
        #expect(rowsRead <= beatsPerRun * 200 * 2 + 1_024)
        #expect(largestBatch <= 256)

        let elapsedSeconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000
        print("measure.preparationRunsBatched journalRows=\(runCount * beatsPerRun + 2) "
            + "selected=\(runs.count) elapsedSeconds=\(String(format: "%.4f", elapsedSeconds))")
    }

    @Test(arguments: [true, false])
    func keptCutFindsTimelineBeyond64LaterRows(sameRevision: Bool) async throws {
        try await Self.checkKeptCutLookup(sameRevision: sameRevision)
    }

    private static func checkKeptCutLookup(sameRevision: Bool) async throws {
        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-kept-cut-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let context = ModelContext(store.container)
        let item = try ItemID(rawValue: "episode")
        let revision = try RevisionID(rawValue: "ready")
        let timeline = try PreparationStatus.PreparationTimeline(
            removed: [try .init(originalStartSeconds: 0, originalEndSeconds: 10, label: "ad", confidence: 1)],
            kept: [try .init(originalStartSeconds: 10, originalEndSeconds: 60, outputStartSeconds: 0)]
        )
        let base: TimeInterval = 1_700_000_000
        context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(entry(
            id: "original", itemID: item.rawValue, requestID: "first", at: base,
            revision: sameRevision ? revision.rawValue : "older", timeline: timeline
        )))
        for index in 1...65 {
            try insert(id: "progress-\(index)", itemID: item.rawValue, requestID: "again",
                       at: Date(timeIntervalSince1970: base + Double(index)), in: context)
        }
        context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(entry(
            id: "kept", itemID: item.rawValue, requestID: "again", at: base + 66, revision: revision.rawValue
        )))
        try context.save()

        let found = try await store.latestPreparationTimeline(for: item, revisionID: revision)
        #expect(found == (sameRevision ? timeline : nil),
                sameRevision ? "kept cut for the same revision is found past 65 newer rows"
                    : "kept cut from a different revision is refused")
    }

    private static func seedHistory(
        in container: ModelContainer, preserving preservedHistory: PreparationJournalEntry,
        sameRequest: String, siblingID: String
    ) throws {
        let context = ModelContext(container)
        context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(preservedHistory))
        context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(Self.entry(
            id: siblingID, itemID: "synthetic-sibling-item", requestID: sameRequest, at: 1_700_000_001
        )))
        for index in 2..<historyCount {
            context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(Self.entry(
                id: "history-\(index)", itemID: "history-item-\(index)", requestID: "history-request-\(index)",
                at: 1_700_000_000 + TimeInterval(index)
            )))
        }
        try context.save()
    }

    private static func entry(
        id: String, itemID: String, requestID: String, at: TimeInterval,
        revision: String? = nil, timeline: PreparationStatus.PreparationTimeline? = nil
    ) throws -> PreparationJournalEntry {
        PreparationJournalEntry(
            id: id, itemID: try ItemID(rawValue: itemID), requestID: requestID,
            status: try PreparationStatus(
                stage: .completed, detail: "Synthetic terminal success", fraction: 1, cancellable: false,
                terminalResult: try PreparationTerminalResult(
                    outcome: .succeeded, revisionID: RevisionID(rawValue: revision ?? "revision-\(id)")
                ), emittedAt: Timestamp(Date(timeIntervalSince1970: at)), timeline: timeline
            )
        )
    }

    private static func insert(
        id: String, itemID: String, requestID: String, at date: Date, in context: ModelContext
    ) throws {
        let entry = PreparationJournalEntry(
            id: id, itemID: try ItemID(rawValue: itemID), requestID: requestID,
            status: try PreparationStatus(stage: .extracting, detail: id, cancellable: true,
                emittedAt: Timestamp(date))
        )
        context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(entry))
    }

    private static func insertQualified(
        id: String, itemID: String, requestID: String, attempt: PreparationAttemptIdentity?,
        at date: Date, in context: ModelContext
    ) throws {
        let entry = PreparationJournalEntry(
            id: id, itemID: try ItemID(rawValue: itemID), requestID: requestID,
            status: try PreparationStatus(stage: .extracting, detail: "handoff beat", cancellable: true,
                emittedAt: Timestamp(date), attempt: attempt)
        )
        context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(entry))
    }
}
