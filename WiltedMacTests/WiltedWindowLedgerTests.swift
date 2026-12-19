import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedWindowLedgerTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testOpeningWithPreparedFailedAndSkippedEpisodesYieldsOneClosedRecord() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-three")
        let ledger = WiltedWindowLedger(directory: directory)
        let opening = base

        let opened = try ledger.open(
            opening: opening, now: opening, transcriptionMode: .local,
            readinessSummary: "Speech ready; model ready"
        )
        XCTAssertEqual(opened.opening, opening)
        XCTAssertNil(opened.closedAt)
        XCTAssertEqual(opened.transcriptionMode, .local)
        XCTAssertEqual(opened.readinessSummary, "Speech ready; model ready")

        try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-prepared", title: "Prepared episode",
                startedAt: opening.addingTimeInterval(10), finishedAt: opening.addingTimeInterval(40),
                outcome: .prepared, transcriptionSeconds: 22, estimatedUSD: nil
            ),
            now: opening.addingTimeInterval(40)
        )
        try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-failed", title: "Failed episode",
                startedAt: opening.addingTimeInterval(45), finishedAt: opening.addingTimeInterval(55),
                outcome: .failed, failureReason: "workerTimedOut", transcriptionSeconds: 5
            ),
            now: opening.addingTimeInterval(55)
        )
        try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-skipped", title: "Skipped episode",
                startedAt: nil, finishedAt: opening.addingTimeInterval(60),
                outcome: .skipped, failureReason: "held"
            ),
            now: opening.addingTimeInterval(60)
        )
        let closedAt = opening.addingTimeInterval(90)
        let closed = try ledger.close(opening: opening, at: closedAt)

        XCTAssertEqual(closed.closedAt, closedAt)
        let records = try ledger.load()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.opening, opening)
        XCTAssertEqual(record.closedAt, closedAt)
        XCTAssertEqual(record.transcriptionMode, .local)
        XCTAssertEqual(record.readinessSummary, "Speech ready; model ready")
        XCTAssertEqual(record.episodes.count, 3)
        XCTAssertEqual(Set(record.episodes.map(\.outcome)), [.prepared, .failed, .skipped])
        let prepared = try XCTUnwrap(record.episodes.first { $0.itemID == "item-prepared" })
        XCTAssertEqual(prepared.title, "Prepared episode")
        XCTAssertEqual(prepared.startedAt, opening.addingTimeInterval(10))
        XCTAssertEqual(prepared.finishedAt, opening.addingTimeInterval(40))
        XCTAssertEqual(prepared.transcriptionSeconds, 22)
        XCTAssertNil(prepared.cloudExecutionSeconds)
        XCTAssertNil(prepared.estimatedUSD)
        XCTAssertEqual(record.episodes.first { $0.itemID == "item-failed" }?.failureReason, "workerTimedOut")
        XCTAssertEqual(record.episodes.first { $0.itemID == "item-skipped" }?.outcome, .skipped)

        let fileURL = directory.appendingPathComponent(WiltedWindowLedger.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testRelaunchMidWindowAppendsToSameRecord() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-relaunch")
        let opening = base
        let first = WiltedWindowLedger(directory: directory)
        _ = try first.open(opening: opening, now: opening)
        try first.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-a", title: "First episode",
                startedAt: opening.addingTimeInterval(1), finishedAt: opening.addingTimeInterval(20),
                outcome: .prepared, transcriptionSeconds: 12
            ),
            now: opening.addingTimeInterval(20)
        )

        let relaunched = WiltedWindowLedger(directory: directory)
        _ = try relaunched.open(opening: opening, now: opening.addingTimeInterval(60))
        try relaunched.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-b", title: "Second episode",
                startedAt: opening.addingTimeInterval(61), finishedAt: opening.addingTimeInterval(80),
                outcome: .failed, failureReason: "extractionFailed", transcriptionSeconds: 4
            ),
            now: opening.addingTimeInterval(80)
        )
        let closedAt = opening.addingTimeInterval(100)
        _ = try relaunched.close(opening: opening, at: closedAt)

        let records = try relaunched.load()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.opening, opening)
        XCTAssertEqual(record.closedAt, closedAt)
        XCTAssertEqual(record.episodes.map(\.itemID), ["item-a", "item-b"])
        XCTAssertEqual(record.episodes.map(\.outcome), [.prepared, .failed])
    }

    func testOldOrExcessRecordsArePrunedAndCorruptFileIsReplaced() throws {
        let oldDirectory = wiltedTemporaryDirectory("window-ledger-prune-age")
        let oldLedger = WiltedWindowLedger(directory: oldDirectory)
        let oldOpening = base
        _ = try oldLedger.open(opening: oldOpening, now: oldOpening)
        try oldLedger.recordEpisode(
            opening: oldOpening,
            episode: .init(itemID: "old", title: "Old", finishedAt: oldOpening, outcome: .prepared),
            now: oldOpening
        )
        let newOpening = oldOpening.addingTimeInterval(15 * 24 * 60 * 60)
        _ = try oldLedger.open(opening: newOpening, now: newOpening)
        let agePruned = try oldLedger.load()
        XCTAssertEqual(agePruned.map(\.opening), [newOpening])

        let capDirectory = wiltedTemporaryDirectory("window-ledger-prune-count")
        let capLedger = WiltedWindowLedger(directory: capDirectory)
        for index in 0..<70 {
            let opening = base.addingTimeInterval(Double(index) * 60)
            _ = try capLedger.open(opening: opening, now: base.addingTimeInterval(70 * 60))
        }
        let capped = try capLedger.load()
        XCTAssertEqual(capped.count, 64)
        XCTAssertEqual(capped.first?.opening, base.addingTimeInterval(69 * 60))
        XCTAssertEqual(capped.last?.opening, base.addingTimeInterval(6 * 60))
        let size = try FileManager.default.attributesOfItem(
            atPath: capDirectory.appendingPathComponent(WiltedWindowLedger.fileName).path
        )[.size] as? NSNumber
        XCTAssertLessThanOrEqual(size?.intValue ?? 0, WiltedWindowLedger.maximumBytes)

        for corrupt in [Data("not a window ledger".utf8), Data(repeating: 0x7b, count: 300 * 1024)] {
            let corruptDirectory = wiltedTemporaryDirectory("window-ledger-corrupt")
            let fileURL = corruptDirectory.appendingPathComponent(WiltedWindowLedger.fileName)
            try WiltedBackgroundFile.write(corrupt, to: fileURL)
            let ledger = WiltedWindowLedger(directory: corruptDirectory)
            let opening = base
            _ = try ledger.open(opening: opening, now: opening)
            try ledger.recordEpisode(
                opening: opening,
                episode: .init(
                    itemID: "recovered", title: "Recovered", finishedAt: opening,
                    outcome: .prepared
                ),
                now: opening
            )
            let records = try ledger.load()
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?.episodes.map(\.itemID), ["recovered"])
            XCTAssertEqual(records.first?.opening, opening)
        }
    }

    func testForegroundAndAfterQuitWritersRecordIntoTheSameWindowRecord() async throws {
        let directory = wiltedTemporaryDirectory("window-ledger-writers")
        // The foreground writer stamps outcomes with the real clock, so the
        // window brackets the current time: it opened 30 minutes ago.
        let localNow = Date()
        let startDate = localNow.addingTimeInterval(-30 * 60)
        let endDate = localNow.addingTimeInterval(210 * 60)
        func localTime(_ date: Date) throws -> WiltedAutomationLocalTime {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            return try XCTUnwrap(WiltedAutomationLocalTime(
                hour: try XCTUnwrap(parts.hour), minute: try XCTUnwrap(parts.minute)
            ))
        }
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try localTime(startDate), end: try localTime(endDate)
        ))
        let opening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: localNow, calendar: .current
        ))
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let preferences = WiltedMacTestPreferences.ephemeral()
        let runner = WiltedBackgroundNoOpPreparationRunner(directory: directory)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            podcastPipelineRunnerFactory: { [runner] in runner },
            preferences: preferences, backgroundExecution: true
        )
        addTeardownBlock { [model] in await model.close() }
        model.store = store
        let settings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual,
            processingPolicy: .offPeak(window), transcriptPolicy: .noLocalSTT, removeAds: false
        )
        model.setAutomationSettings(settings)
        model.configurePreparationPipeline(store, background: false)

        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/window-ledger.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let created = Timestamp(opening.addingTimeInterval(-3600))
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Window fixture", createdAt: created
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
        let policy = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        let policyData = try JSONEncoder().encode(policy)
        let processingData = try XCTUnwrap(WiltedMacModel.encodeOffPeakProcessingPolicy(
            .offPeak(window), admittedAt: opening
        ))

        func seed(_ guid: String) async throws -> (id: ItemID, contentHash: String) {
            let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/\(guid).mp3"))
            let id = try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: guid, enclosureURL: enclosure
            )
            try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
                episodeID: id, guid: guid, feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                directory: directory, store: store, created: Timestamp(opening.addingTimeInterval(-120))
            )
            let download = try await store.download(for: id)
            let hash = try XCTUnwrap(download?.contentHash)
            return (id, hash)
        }
        func member(_ id: ItemID, sequence: Int, hash: String) -> WiltedOffPeakBatch.Member {
            WiltedOffPeakBatch.Member(
                episodeID: id.rawValue, requestSequence: sequence,
                attemptCount: 0, contentHash: hash
            )
        }
        func issue(_ id: ItemID, sequence: Int) async throws {
            _ = try await store.issueWorkTicket(
                kind: .podcastPreparation, subjectID: id.rawValue,
                policySnapshot: policyData, processingPolicy: processingData,
                requestedAt: Timestamp(opening.addingTimeInterval(-60)),
                requestSequence: sequence
            )
        }

        let first = try await seed("foreground-episode")
        let second = try await seed("after-quit-episode")
        try await issue(first.id, sequence: 1)
        let batchLedger = WiltedOffPeakLedger(directory: directory)
        _ = try batchLedger.signal(opening: opening, window: window, now: localNow, calendar: .current)
        let members = [
            member(first.id, sequence: 1, hash: first.contentHash),
            member(second.id, sequence: 2, hash: second.contentHash),
        ]
        XCTAssertTrue(try batchLedger.seal(
            opening: opening, window: window, members: members, now: localNow, calendar: .current
        ))

        await model.reloadLibraryRowsForTesting()
        let ledger = WiltedWindowLedger(directory: directory)
        try await model.runOffPeakOpening(
            opening, session: nil, now: { Date() }
        )
        let deadline = ContinuousClock.now + .seconds(20)
        var foregroundRecord: WiltedWindowRecord?
        while ContinuousClock.now < deadline {
            foregroundRecord = try? ledger.current(opening: opening)
            if foregroundRecord?.episodes.contains(where: {
                $0.itemID == first.id.rawValue && $0.outcome == .prepared
            }) == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(
            foregroundRecord?.episodes.first { $0.itemID == first.id.rawValue }?.outcome,
            .prepared, "the foreground writer records the first episode: \(String(describing: foregroundRecord?.episodes))"
        )
        XCTAssertNil(foregroundRecord?.closedAt, "the window stays open while a member is pending")

        try await issue(second.id, sequence: 2)
        await model.reloadLibraryRowsForTesting()
        let session = WiltedBackgroundSession(directory: directory, enabled: { true })
        try await model.runOffPeakOpening(
            opening, session: session, now: { Date() }
        )

        let records = try ledger.load()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.opening, opening)
        XCTAssertEqual(Set(record.episodes.map(\.itemID)), [first.id.rawValue, second.id.rawValue])
        XCTAssertTrue(record.episodes.allSatisfy { $0.outcome == .prepared })
        XCTAssertNotNil(record.closedAt, "the after-Quit writer closes the same record")
    }

    func testArchiveKeepsNoticeWindowAndDropsOtherNoticeCategories() async throws {
        let directory = wiltedTemporaryDirectory("window-log-archive")
        let file = WiltedMacRotatingLogFile(
            url: directory.appendingPathComponent("wilted.log"),
            maximumBytes: 100_000, backupCount: 2
        )
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func entry(
            _ marker: String, level: WiltedMacLogArchiveEntry.Level,
            category: String, offset: TimeInterval
        ) -> WiltedMacLogArchiveEntry {
            WiltedMacLogArchiveEntry(
                date: start.addingTimeInterval(offset), level: level,
                subsystem: "com.zerodelta.wilted.mac", category: category,
                components: [.init(literal: marker, placeholder: "", argument: .none)]
            )
        }
        let windowNotice = entry("window-notice-marker", level: .notice, category: "Window", offset: 0)
        let otherNotice = entry("other-notice-marker", level: .notice, category: "OffPeak", offset: 1)
        let windowDebug = entry("window-debug-marker", level: .debug, category: "Window", offset: 2)
        let entries = [windowNotice, otherNotice, windowDebug]
        let archive = WiltedMacLogArchive(file: file, source: { _ in entries })

        let count = await archive.archivePass()

        XCTAssertEqual(count, 1)
        let rendered = try String(contentsOf: file.url, encoding: .utf8)
        XCTAssertTrue(rendered.contains("window-notice-marker"))
        XCTAssertTrue(rendered.contains(" notice "))
        XCTAssertFalse(rendered.contains("other-notice-marker"))
        XCTAssertFalse(rendered.contains("window-debug-marker"))
        XCTAssertNotNil(WiltedMacLogLine.render(windowNotice))
        XCTAssertNil(WiltedMacLogLine.render(otherNotice))
    }

    func testHeldLockFailsWindowWriteExplicitlyAfterRetries() async throws {
        let directory = wiltedTemporaryDirectory("window-ledger-held-lock")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard case let .acquired(lock) = try WiltedBackgroundFileLock.acquire(
            directory: directory, name: WiltedWindowLedger.lockName, nonblocking: true
        ) else {
            return XCTFail("fixture must hold the window ledger lock")
        }
        defer { lock.release() }
        let ledger = WiltedWindowLedger(directory: directory)
        let opening = base
        do {
            _ = try await ledger.perform { try $0.open(opening: opening, now: opening) }
            XCTFail("a held lock must fail the write explicitly")
        } catch {
            XCTAssertEqual(error as? WiltedWindowLedger.LedgerError, .lockUnavailable)
        }
    }
}
