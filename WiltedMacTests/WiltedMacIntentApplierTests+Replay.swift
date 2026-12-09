import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// At-most-once application, replay and restart for the phone intent applier.
extension WiltedMacIntentApplierTests {
    // MARK: At most once, replay, restart

    func testRepeatedIntentIdIsNotReappliedAfterARestart() async throws {
        let cases: [(label: String, directory: String, action: LibraryIntent.Action, intentID: String, seedsEntry: Bool)] = [
            ("keep", "intent-applier-restart", .keep(entryID: ids[0]), "k-3", true),
            ("subscribe", "applier-add-restart", .subscribe(feedURL: feedURL), "sub-restart", false),
        ]
        for testCase in cases {
            let directory = wiltedTemporaryDirectory(testCase.directory)
            let server = InMemoryLibraryServer(writerDeviceID: mac)
            let first = rig(directory: directory, server: server)
            if testCase.seedsEntry { first.host.states[ids[0]] = .live(queued: false, started: false) }
            let repeated = try intent(testCase.action, id: testCase.intentID)
            try await first.applier.apply(repeated)

            // A fresh process: new host, applier, ledger and book over the same files and server.
            let second = rig(directory: directory, server: server)
            if testCase.seedsEntry { second.host.states[ids[0]] = .live(queued: false, started: false) }
            try await second.applier.apply(repeated)

            XCTAssertEqual(second.host.calls, [], "\(testCase.label): the ledger keeps a restarted Mac from applying twice")
            XCTAssertEqual(second.appliedCount.value, 0, testCase.label)
            let published = try await outcomes(first)
            XCTAssertEqual(published.map(\.intentID), [testCase.intentID], "\(testCase.label): one outcome, the first")
            XCTAssertEqual(published.first?.disposition, .applied, testCase.label)
        }
    }

    func testAFailedPublishIsRetriedFromTheSavedOutcomeWithoutApplyingAgain() async throws {
        let cases: [(label: String, directory: String, uncertainSave: Bool, intentID: String)] = [
            ("certain save", "intent-applier-publish", false, "k-4"),
            ("uncertain first save", "intent-applier-uncertain-offline", true, "k-uncertain-offline"),
        ]
        for testCase in cases {
            let directory = wiltedTemporaryDirectory(testCase.directory)
            let server = InMemoryLibraryServer(writerDeviceID: mac)
            let writer = ScriptedOutcomeWriter(uncertainSaves: testCase.uncertainSave ? [1] : [])
            // A transport that is not the writer cannot publish outcomes, standing in for an outage.
            let offline = rig(
                directory: directory, server: server, writer: "not-the-writer", bookWrite: writer.write)
            offline.host.states[ids[0]] = .live(queued: false, started: false)
            let keep = try intent(.keep(entryID: ids[0]), id: testCase.intentID)
            do {
                try await offline.applier.apply(keep)
                XCTFail("\(testCase.label): a failed publish must surface so the sink retries")
            } catch {}
            XCTAssertEqual(offline.host.calls, ["keep item-a"], testCase.label)
            if testCase.uncertainSave {
                XCTAssertEqual(writer.calls, 1, "the landed outcome is saved unpublished; the publish failed")
            }
            let before = try await outcomes(offline)
            XCTAssertTrue(before.isEmpty, testCase.label)

            let online = rig(directory: directory, server: server)
            try await online.applier.apply(keep)

            XCTAssertEqual(online.host.calls, [],
                           "\(testCase.label): the retry republishes the saved outcome; it does not apply again")
            let published = try await outcomes(online)
            XCTAssertEqual(published.map(\.intentID), [testCase.intentID], testCase.label)
            XCTAssertEqual(published.first?.disposition, .applied, testCase.label)
        }
    }

    func testAnUncertainOutcomeSaveKeepsAppliedAcrossRetryAndRestartAndRunsTheHostOnce() async throws {
        let directory = wiltedTemporaryDirectory("intent-applier-uncertain-save")
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let writer = ScriptedOutcomeWriter(uncertainSaves: [1, 2])
        let first = rig(directory: directory, server: server, bookWrite: writer.write)
        first.host.states[ids[0]] = .live(queued: false, started: false)
        let keep = try intent(.keep(entryID: ids[0]), id: "k-uncertain")

        try await first.applier.apply(keep)

        XCTAssertEqual(first.host.calls, ["keep item-a"])
        XCTAssertEqual(first.appliedCount.value, 1)
        XCTAssertEqual(writer.calls, 2, "the applied save and its published mark both landed with an uncertain folder sync")
        let savedEntry = await first.book.entry(for: "k-uncertain")
        XCTAssertEqual(savedEntry?.outcome.disposition, .applied)
        XCTAssertEqual(savedEntry?.published, true)
        let published = try await outcomes(first)
        XCTAssertEqual(published.map(\.intentID), ["k-uncertain"])
        XCTAssertEqual(published.first?.disposition, .applied)

        try await first.applier.apply(keep)
        XCTAssertEqual(first.host.calls, ["keep item-a"], "the saved outcome is not applied again")
        XCTAssertEqual(writer.calls, 2, "a published outcome needs no further save")

        let restarted = rig(directory: directory, server: server)
        restarted.host.states[ids[0]] = .live(queued: false, started: false)
        let restartedEntry = await restarted.book.entry(for: "k-uncertain")
        XCTAssertEqual(restartedEntry?.published, true, "the landed published mark survives a restart")
        try await restarted.applier.apply(keep)

        XCTAssertEqual(restarted.host.calls, [], "a restarted book holds the applied outcome")
        XCTAssertEqual(restarted.appliedCount.value, 0)
        let restartedOutcomes = try await outcomes(restarted)
        XCTAssertEqual(restartedOutcomes.count, 1)
    }

    func testAnOutcomeSaveThatFailsBeforeTheRenameStillPropagates() async throws {
        let directory = wiltedTemporaryDirectory("intent-applier-before-rename")
        let writer = ScriptedOutcomeWriter(failingBeforeRename: 1)
        let r = rig(directory: directory, bookWrite: writer.write)
        r.host.states[ids[0]] = .live(queued: false, started: false)
        let keep = try intent(.keep(entryID: ids[0]), id: "k-before-rename")

        do {
            try await r.applier.apply(keep)
            XCTFail("a save that never reached the file must throw")
        } catch {}

        XCTAssertEqual(r.host.calls, ["keep item-a"])
        XCTAssertEqual(r.appliedCount.value, 0, "the republish trigger waits for a landed outcome")
        let saved = await r.book.entry(for: "k-before-rename")
        XCTAssertNil(saved)
    }

    func testAnIntentBegunButNeverAnsweredResumesItsEffectAndPublishesTheStoredOutcome() async throws {
        let receipts = InMemoryDecisionIntentReceipts()
        let host = FakeDecisionHost()
        host.decisionReceipts = receipts
        host.states[ids[0]] = .live(queued: false, started: false)
        let keep = try intent(.keep(entryID: ids[0]), id: "k-5")
        // An earlier run wrote the begun receipt, then died before any answer was saved.
        _ = try await receipts.beginDecisionIntentReceipt(
            keep, outcome: .applied(for: keep, at: clock), completed: false, now: clock)
        let r = rig(host: host)

        try await r.applier.apply(keep)

        XCTAssertEqual(host.calls, ["keep item-a"], "the owed effect runs once on the replay")
        let published = try await outcomes(r)
        XCTAssertEqual(published.first?.disposition, .applied, "the stored outcome is the one published")
    }
}
