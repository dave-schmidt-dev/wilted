import Foundation
import XCTest
@testable import WiltedLibrary

final class PreparationAuthorityJournalTests: XCTestCase {
    func testSyntheticJournalFreezesLocalAndSurvivesRestart() throws {
        let (root, _, library, store, snapshot) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try PreparationAuthorityJournal(phase: .drainingLocal, scope: snapshot.scope,
                                                      transferID: "transfer-test", snapshot: snapshot)
        try store.save(journal, expectedGeneration: 0)
        XCTAssertEqual(try store.load(), journal)
        XCTAssertThrowsError(try store.requireLocalAdmission())

        let reopenedEnvironment = try PreparationAuthorityStoreEnvironment.openIsolatedSyntheticDirectory(at: root)
        let reopened = try PreparationAuthorityJournalStore(libraryURL: library, feedID: snapshot.scope.feedID,
                                                            environment: reopenedEnvironment)
        XCTAssertEqual(try reopened.load(), journal)
        XCTAssertThrowsError(try reopened.requireLocalAdmission())
    }

    func testMissingUsedSidecarAndRestoredOlderSidecarFailClosedAcrossFeeds() throws {
        let (root, environment, library, feedA, snapshotA) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshotB = try makeSnapshot(feedID: "feed-b")
        let feedB = try PreparationAuthorityJournalStore(libraryURL: library, feedID: snapshotB.scope.feedID,
                                                         environment: environment)
        let journalA = try PreparationAuthorityJournal(phase: .drainingLocal, scope: snapshotA.scope,
                                                        transferID: "transfer-a", snapshot: snapshotA)
        try feedA.save(journalA, expectedGeneration: 0)
        let backup = root.appendingPathComponent("old-sidecar.json")
        try FileManager.default.copyItem(at: feedA.url, to: backup)
        let journalB = try PreparationAuthorityJournal(phase: .drainingLocal, scope: snapshotB.scope,
                                                        transferID: "transfer-b", snapshot: snapshotB)
        try feedB.save(journalB, expectedGeneration: 0)
        try Data(contentsOf: backup).write(to: feedA.url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: feedA.url.path)
        XCTAssertThrowsError(try feedA.load(), "A restored sidecar omitted feed B's marker high-water.")

        try FileManager.default.removeItem(at: feedA.url)
        XCTAssertThrowsError(try feedA.requireLocalAdmission(), "A used marker with a missing manifest must stay closed.")
    }

    func testConcurrentCompareAndSwapAllowsOnlyOneSameFeedWriter() throws {
        let (root, _, _, store, snapshot) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let successes = Counter()
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            guard let journal = try? PreparationAuthorityJournal(
                journalID: UUID().uuidString.lowercased(), phase: .drainingLocal, scope: snapshot.scope,
                transferID: "transfer-\(index)", snapshot: snapshot
            ) else { return }
            do {
                try store.save(journal, expectedGeneration: 0)
                successes.increment()
            } catch { }
        }
        XCTAssertEqual(successes.value, 1)
    }

    func testAcknowledgedHandbackRepairsMarkerRollbackAndKeepsSupplementForNextOptIn() throws {
        let (root, _, library, store, snapshot) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let draining = try PreparationAuthorityJournal(phase: .drainingLocal, scope: snapshot.scope,
                                                       transferID: "transfer-first", snapshot: snapshot)
        try store.save(draining, expectedGeneration: 0)
        let applying = try draining.advancing(to: .applyingLocal)
        try store.save(applying, expectedGeneration: draining.generation)
        let markerURL = root.appendingPathComponent(".wilted-authority-test")
        let preAcknowledgmentMarker = try Data(contentsOf: markerURL)
        let localScope = try snapshot.scope.advancingEpoch()
        XCTAssertThrowsError(try store.removeAfterConfirmedLocal(applying.journalID,
                                                                  confirmedGeneration: applying.generation + 3,
                                                                  localScope: localScope))
        XCTAssertEqual(try store.load(), applying, "a wrong server generation must keep the pending handback")
        XCTAssertThrowsError(try store.requireLocalAdmission(), "Local stays frozen until the exact acknowledgment")
        try store.removeAfterConfirmedLocal(applying.journalID, confirmedGeneration: 3, localScope: localScope)
        XCTAssertEqual(try store.confirmedSupplementalSnapshot(), snapshot)

        try preAcknowledgmentMarker.write(to: markerURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerURL.path)
        XCTAssertNoThrow(try store.reconcileMarkerHighWater())
        XCTAssertNoThrow(try store.requireLocalAdmission())

        let nextSnapshot = try snapshot.rebinding(to: localScope)
        let nextDrain = try PreparationAuthorityJournal(generation: 4, phase: .drainingLocal, scope: localScope,
                                                        transferID: "transfer-second", snapshot: nextSnapshot)
        let reopenedEnvironment = try PreparationAuthorityStoreEnvironment.openIsolatedSyntheticDirectory(at: root)
        let reopened = try PreparationAuthorityJournalStore(libraryURL: library, feedID: localScope.feedID,
                                                            environment: reopenedEnvironment)
        try reopened.save(nextDrain, expectedGeneration: 3)
        XCTAssertEqual(try reopened.supplementalSnapshotForOptInCapture(), snapshot)
        let preparing = try nextDrain.advancing(to: .preparingCloud, snapshot: nextSnapshot)
        try reopened.save(preparing, expectedGeneration: nextDrain.generation)
        XCTAssertEqual(try reopened.supplementalSnapshotForOptInCapture(), snapshot)
    }

    func testConfirmedHandbackAtIntMaxRejectsWithoutEpochOverflow() throws {
        let (root, _, _, store, snapshot) = try makeStore(epoch: Int.max)
        defer { try? FileManager.default.removeItem(at: root) }
        let draining = try PreparationAuthorityJournal(phase: .drainingLocal, scope: snapshot.scope,
                                                       transferID: "transfer-max-epoch", snapshot: snapshot)
        try store.save(draining, expectedGeneration: 0)
        let applying = try draining.advancing(to: .applyingLocal)
        try store.save(applying, expectedGeneration: draining.generation)
        XCTAssertThrowsError(try store.removeAfterConfirmedLocal(applying.journalID,
                                                                  confirmedGeneration: applying.generation + 1,
                                                                  localScope: snapshot.scope))
        XCTAssertEqual(try store.load(), applying)
        XCTAssertThrowsError(try store.requireLocalAdmission())
    }

    func testPriorCloudScopeDeltaTwoNearIntMaxFailsClosedWithoutOverflow() throws {
        let (root, _, _, store, priorSnapshot) = try makeStore(epoch: Int.max - 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let maxScope = try priorSnapshot.scope.advancingEpoch()
        let applying = try PreparationAuthorityJournal(phase: .applyingLocal, scope: priorSnapshot.scope,
                                                       transferID: "transfer-near-max", snapshot: priorSnapshot)
        try store.save(applying, expectedGeneration: 0)
        try store.removeAfterConfirmedLocal(applying.journalID, confirmedGeneration: 2, localScope: maxScope)

        let maxSnapshot = try PreparationAuthoritySnapshot(scope: maxScope, records: priorSnapshot.records)
        let impossibleActive = try PreparationAuthorityJournal(generation: 3, phase: .activeCloud,
                                                               scope: maxScope, transferID: "transfer-next",
                                                               snapshot: maxSnapshot)
        XCTAssertThrowsError(try store.save(impossibleActive, expectedGeneration: 2),
                             "the retained scope cannot be two epochs before Int.max without overflowing")
        XCTAssertThrowsError(try store.requireLocalAdmission(), "an invalid retained scope must keep Local closed")
    }

    func testProductionLocalNoSidecarIsNoOpButCannotOpenMarkedSyntheticStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wilted-authority-test-production-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library.sqlite")
        try Data().write(to: library)
        let local = try PreparationAuthorityJournalStore(libraryURL: library, feedID: "feed-a")
        XCTAssertNoThrow(try local.requireLocalAdmission())
        let syntheticRoot = root.appendingPathComponent("wilted-authority-test-isolated")
        _ = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: syntheticRoot)
        let syntheticLibrary = syntheticRoot.appendingPathComponent("library.sqlite")
        try Data("synthetic store binding".utf8).write(to: syntheticLibrary)
        XCTAssertThrowsError(try PreparationAuthorityJournalStore(libraryURL: syntheticLibrary, feedID: "feed-a"))
    }

    private func makeStore(epoch: Int = 0) throws -> (URL, PreparationAuthorityStoreEnvironment, URL,
                                         PreparationAuthorityJournalStore, PreparationAuthoritySnapshot) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wilted-authority-test-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        let library = root.appendingPathComponent("library.sqlite")
        try Data("synthetic store binding".utf8).write(to: library)
        let snapshot = try makeSnapshot(feedID: "feed-a", epoch: epoch)
        let store = try PreparationAuthorityJournalStore(libraryURL: library, feedID: snapshot.scope.feedID,
                                                         environment: environment)
        return (root, environment, library, store, snapshot)
    }

    private func makeSnapshot(feedID: String, epoch: Int = 0) throws -> PreparationAuthoritySnapshot {
        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "project-test",
                                                  producerID: "mac-test", feedID: feedID, epoch: epoch)
        let fingerprint = "sha256:" + String(repeating: "0", count: 64)
        let episode = try PreparationAuthorityEpisode(episodeID: "episode-one", fingerprint: fingerprint,
                                                       publishedAtMilliseconds: nil, durationMilliseconds: nil, byteCount: nil,
                                                       eligibility: .eligible, decision: .keep,
                                                       duplicateState: .none, duplicateMembers: [])
        let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
        let policy = try PreparationAuthorityPolicy(autoKeep: false, autoDownload: false, autoPrepare: false,
                                                     keptLimit: nil, removeAds: true, timezone: "UTC",
                                                     offPeakStartMinute: nil, offPeakEndMinute: nil)
        return try PreparationAuthoritySnapshot(scope: scope, records: [
            .episode(episode), .cursor(cursor), .policy(policy)
        ])
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return storage }
    func increment() { lock.lock(); storage += 1; lock.unlock() }
}
