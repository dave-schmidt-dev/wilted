import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacOffPeakTests: XCTestCase {
    private struct Fixture {
        let store: LocalLibraryStore
        let model: WiltedMacModel
        let session: WiltedBackgroundSession
        let ledger: WiltedOffPeakLedger
        let window: WiltedAutomationOffPeakWindow
        let opening: Date
        let ids: [ItemID]
    }

    /// A late callback can use the original alarm, never the intervening arrivals.
    func testDelayedHandoffChecksCompletionAndAdmissionAtTheActualOpening() async throws {
        let f = try await fixture(times: [(0, 0), (60, -60), (-60, 60)])
        let delayed = f.opening.addingTimeInterval(180)
        let pending = try f.ledger.signal(opening: f.opening, window: f.window, now: f.opening)
        XCTAssertNotNil(pending)
        XCTAssertNil(pending?.members)
        try await f.model.runOffPeakOpening(f.opening, session: f.session, now: { delayed })
        let batch = try XCTUnwrap(try f.ledger.current(window: f.window, now: delayed))
        XCTAssertEqual(batch.members?.map(\.episodeID), [f.ids[0].rawValue])
        try await f.model.runOffPeakOpening(f.opening, session: nil, now: { delayed })
        for (index, id) in f.ids.enumerated() {
            let ticket = try await f.store.workTicket(kind: .podcastPreparation, subjectID: id.rawValue)
            XCTAssertEqual(ticket?.attemptCount, index == 0 ? 1 : 0)
            XCTAssertEqual(ticket?.state, index == 0 ? .succeeded : .pending)
        }

        let next = try XCTUnwrap(WiltedOffPeakSchedule.nextOpening(for: f.window, after: delayed))
        try await f.model.runOffPeakOpening(next, session: f.session, now: { next })
        let tomorrow = try XCTUnwrap(try f.ledger.current(window: f.window, now: next))
        XCTAssertEqual(tomorrow.members?.map(\.episodeID), f.ids.dropFirst().map(\.rawValue))
        for id in f.ids {
            let ticket = try await f.store.workTicket(kind: .podcastPreparation, subjectID: id.rawValue)
            XCTAssertEqual(ticket?.attemptCount, 1)
            XCTAssertEqual(ticket?.state, .succeeded)
        }
        XCTAssertEqual(try f.session.history.load().map(\.outcome), [.completed, .completed, .completed])
    }

    func testEmptyOpeningStaysEmptyWhenTheOtherOwnerTakesOver() async throws {
        let f = try await fixture(times: [(60, -60)])
        let delayed = f.opening.addingTimeInterval(180)
        try await f.model.runOffPeakOpening(f.opening, session: nil, now: { delayed })
        let batch = try XCTUnwrap(try f.ledger.current(window: f.window, now: delayed))
        XCTAssertEqual(batch.members, [])
        try await f.model.runOffPeakOpening(f.opening, session: f.session, now: { delayed })
        let rows = try f.session.history.load()
        XCTAssertEqual(rows.map(\.reason), [.noWork])
        XCTAssertEqual(rows.map(\.afterQuit), [false])
        let ticket = try await f.store.workTicket(kind: .podcastPreparation, subjectID: f.ids[0].rawValue)
        XCTAssertEqual(ticket?.state, .pending)
        XCTAssertEqual(ticket?.attemptCount, 0)
    }

    private func fixture(times: [(completion: TimeInterval, admission: TimeInterval)]) async throws -> Fixture {
        let directory = wiltedTemporaryDirectory("daily-off-peak-handoff")
        // The real helper pipeline timestamps its output with the system
        // clock, so both simulated openings must precede that completion.
        let opening = try XCTUnwrap(Calendar.current.date(from: DateComponents(
            year: 2025, month: 1, day: 15, hour: 1, minute: 0
        )))
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try XCTUnwrap(WiltedAutomationLocalTime(hour: 1, minute: 0)),
            end: try XCTUnwrap(WiltedAutomationLocalTime(hour: 5, minute: 0))
        ))
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let runner = WiltedBackgroundNoOpPreparationRunner(directory: directory)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, podcastPipelineRunnerFactory: { runner },
            preferences: WiltedMacTestPreferences.ephemeral(), backgroundExecution: true
        )
        addTeardownBlock { await model.close() }
        model.store = store
        model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: .offPeak(window),
            transcriptPolicy: .noLocalSTT, removeAds: false
        ))
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/daily-handoff.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let requested = Timestamp(opening.addingTimeInterval(-60))
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Daily fixture", createdAt: requested
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: requested))
        let snapshot = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        var ids: [ItemID] = []
        for (index, timing) in times.enumerated() {
            let guid = "daily-\(index)"
            let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/\(guid).mp3"))
            let id = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosure)
            try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
                episodeID: id, guid: guid, feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                directory: directory, store: store, created: Timestamp(opening.addingTimeInterval(timing.completion))
            )
            let encoded = try XCTUnwrap(WiltedMacModel.encodeOffPeakProcessingPolicy(
                .offPeak(window), admittedAt: opening.addingTimeInterval(timing.admission)
            ))
            try await store.issueWorkTicket(
                kind: .podcastPreparation, subjectID: id.rawValue, policySnapshot: JSONEncoder().encode(snapshot),
                processingPolicy: encoded, requestedAt: requested, requestSequence: index + 1
            )
            ids.append(id)
        }
        return Fixture(
            store: store, model: model, session: WiltedBackgroundSession(directory: directory, enabled: { true }),
            ledger: WiltedOffPeakLedger(directory: directory), window: window, opening: opening, ids: ids
        )
    }
}
