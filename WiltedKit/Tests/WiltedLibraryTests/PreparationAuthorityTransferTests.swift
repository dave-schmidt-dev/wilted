import Foundation
import XCTest
@testable import WiltedLibrary

final class PreparationAuthorityTransferTests: XCTestCase {
    func testSwiftCoordinatorUsesFreshPythonSQLiteProcessesForBothDirections() async throws {
        let fixture = try loadFixture()
        let snapshot = try JSONDecoder().decode(PreparationAuthoritySnapshot.self,
                                                 from: JSONSerialization.data(withJSONObject: try XCTUnwrap(fixture["snapshot"])))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-authority-test-wire-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library.sqlite")
        try Data("synthetic Swift store binding".utf8).write(to: library)
        let journal = try PreparationAuthorityJournalStore(libraryURL: library, feedID: snapshot.scope.feedID,
                                                           environment: environment)
        let bridge = PythonAuthorityBridge(repoRoot: repositoryRoot(), storeRoot: root)
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: bridge)
        let activeScope = try await coordinator.beginOptIn(snapshot: snapshot, drainLocalWork: {},
                                                            captureStableSnapshot: { snapshot })
        XCTAssertEqual(activeScope.epoch, 1)
        let activation = try await coordinator.confirmCloudAuthority()
        XCTAssertEqual(activation.snapshotDigest, try snapshot.rebinding(to: activeScope).digest)

        do {
            _ = try await coordinator.claim(claimID: "claim-prepared", episodeID: "episode-c", intentID: "intent-prepared")
            XCTFail("an existing prepared revision cannot be claimed again")
        } catch PreparationAuthorityError.serverRejected("episode_not_admitted") { }
        do {
            _ = try await coordinator.claim(claimID: "claim-same", episodeID: "episode-d", intentID: "intent-same")
            XCTFail("a same-as row cannot receive autonomous cloud work")
        } catch PreparationAuthorityError.serverRejected("episode_not_admitted") { }
        let claim = try await coordinator.claim(claimID: "claim-wire-1", episodeID: "episode-b", intentID: "intent-wire-1")
        XCTAssertEqual(claim.claimID, "claim-wire-1")
        try await coordinator.publish(claimID: claim.claimID, claimToken: claim.token, revisionID: "rev-wire-1")
        let afterPublish = try await coordinator.confirmCloudAuthority()
        XCTAssertEqual(afterPublish.snapshotDigest, activation.snapshotDigest,
                       "immutable activation proof survives the live snapshot update")

        do {
            _ = try await coordinator.returnToLocal { _ in throw SyntheticImportFailure.interrupted }
            XCTFail("simulated interrupted import must leave a durable applying phase")
        } catch SyntheticImportFailure.interrupted { }

        let reopenedEnvironment = try PreparationAuthorityStoreEnvironment.openIsolatedSyntheticDirectory(at: root)
        let reopenedJournal = try PreparationAuthorityJournalStore(libraryURL: library, feedID: snapshot.scope.feedID,
                                                                   environment: reopenedEnvironment)
        let restartedCoordinator = PreparationAuthorityCoordinator(journal: reopenedJournal, transport: bridge)
        let imported = ImportCapture()
        let localScope = try await restartedCoordinator.resumeReturn { returned in
            guard returned.records.first(where: { $0.id == "episode-b" })?.episode?.preparedRevisionID == "rev-wire-1" else {
                throw SyntheticImportFailure.wrongSnapshot
            }
            imported.set(returned.digest)
        }
        XCTAssertEqual(localScope.epoch, 2)
        XCTAssertEqual(imported.get(), try afterPublishSnapshotDigest(snapshot: snapshot, active: activeScope))
        do { try await restartedCoordinator.requireLocalAdmission() }
        catch { XCTFail("confirmed Local handback should reopen admission") }
    }

    func testFinalReturnRejectsGenerationJumpAndResumesAtExactGeneration() async throws {
        let initialSnapshot = try loadFixtureSnapshot()
        let cloudScope = try initialSnapshot.scope.advancingEpoch()
        let cloudSnapshot = try initialSnapshot.rebinding(to: cloudScope)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-authority-test-generation-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library.sqlite")
        try Data("synthetic Swift store binding".utf8).write(to: library)
        let journal = try PreparationAuthorityJournalStore(libraryURL: library, feedID: cloudScope.feedID,
                                                           environment: environment)
        let draining = try PreparationAuthorityJournal(phase: .drainingLocal, scope: cloudScope,
                                                       transferID: "transfer-generation", snapshot: cloudSnapshot)
        try journal.save(draining, expectedGeneration: 0)
        let applying = try draining.advancing(to: .applyingLocal)
        try journal.save(applying, expectedGeneration: draining.generation)
        let expectedLocalScope = try cloudScope.advancingEpoch()
        let transport = ReturnGenerationTransport(scope: expectedLocalScope, journalID: applying.journalID)
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: transport)

        do {
            _ = try await coordinator.resumeReturn { _ in }
            XCTFail("a finishReturn generation jump must not open Local")
        } catch PreparationAuthorityError.staleJournal { }
        XCTAssertEqual(try journal.load(), applying, "the bad acknowledgment must leave the handback pending")
        do {
            try await coordinator.requireLocalAdmission()
            XCTFail("Local admission stays closed after a wrong acknowledgment")
        } catch PreparationAuthorityError.localWorkFrozen { }

        let returnedScope = try await coordinator.resumeReturn { _ in }
        XCTAssertEqual(returnedScope, expectedLocalScope)
        XCTAssertNil(try journal.load())
        try await coordinator.requireLocalAdmission()
        let sendCount = await transport.sendCount()
        XCTAssertEqual(sendCount, 2, "the exact reply must be usable on retry")
    }

    private func loadFixtureSnapshot() throws -> PreparationAuthoritySnapshot {
        let fixture = try loadFixture()
        return try JSONDecoder().decode(PreparationAuthoritySnapshot.self,
                                        from: JSONSerialization.data(withJSONObject: try XCTUnwrap(fixture["snapshot"])))
    }

    private func afterPublishSnapshotDigest(snapshot: PreparationAuthoritySnapshot,
                                            active: PreparationAuthorityScope) throws -> String {
        var records = snapshot.records
        guard let index = records.firstIndex(where: { $0.id == "episode-b" }),
              let episode = records[index].episode else { throw PreparationAuthorityError.invalidSnapshot }
        let revised = try PreparationAuthorityEpisode(episodeID: episode.episodeID, fingerprint: episode.fingerprint,
                                                       publishedAtMilliseconds: episode.publishedAtMilliseconds,
                                                       durationMilliseconds: episode.durationMilliseconds,
                                                       byteCount: episode.byteCount, eligibility: episode.eligibility,
                                                       decision: episode.decision, duplicateState: episode.duplicateState,
                                                       duplicateMembers: episode.duplicateMembers,
                                                       preparedRevisionID: "rev-wire-1")
        records[index] = .episode(revised)
        return try PreparationAuthoritySnapshot(scope: active, records: records).digest
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func loadFixture() throws -> [String: Any] {
        let path = repositoryRoot().appendingPathComponent("Server/tests/fixtures/authority.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    }
}

private enum SyntheticImportFailure: Error { case interrupted, wrongSnapshot }

private final class ImportCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String?
    func set(_ value: String) { lock.lock(); storage = value; lock.unlock() }
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return storage }
}

private struct PythonAuthorityBridge: PreparationAuthorityTransport {
    let repoRoot: URL
    let storeRoot: URL

    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        try await Task.detached(priority: .utility) {
            try Self.perform(request, repoRoot: repoRoot, storeRoot: storeRoot)
        }.value
    }

    private static func perform(_ request: PreparationAuthorityRequest,
                                repoRoot: URL, storeRoot: URL) throws -> PreparationAuthorityReply {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-Bs", "-m", "Server.authority_bridge", "--store-dir", storeRoot.path]
        // macOS Foundation can ignore the gate's TMPDIR override. Both runtimes
        // must check the synthetic store against the same system temporary root.
        process.environment = [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
            "TMPDIR": FileManager.default.temporaryDirectory.path,
        ]
        process.currentDirectoryURL = repoRoot
        let input = Pipe()
        let outputURL = storeRoot.appendingPathComponent("reply-\(UUID().uuidString.lowercased()).json")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw PreparationAuthorityError.activeAuthorityUnavailable
        }
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let output = try FileHandle(forWritingTo: outputURL)
        let terminated = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in terminated.signal() }
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: request.wireData() + Data([0x0A]))
        try input.fileHandleForWriting.close()
        guard terminated.wait(timeout: .now() + 10) == .success else {
            process.terminate()
            _ = terminated.wait(timeout: .now() + 1)
            output.closeFile()
            throw PreparationAuthorityError.activeAuthorityUnavailable
        }
        output.closeFile()
        guard process.terminationStatus == 0 else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        let data = try Data(contentsOf: outputURL)
        let reply = try JSONDecoder().decode(PreparationAuthorityReply.self, from: data)
        try reply.validate()
        return reply
    }
}

private actor ReturnGenerationTransport: PreparationAuthorityTransport {
    private let localScope: PreparationAuthorityScope
    private let journalID: String
    private var requests = 0

    init(scope: PreparationAuthorityScope, journalID: String) {
        self.localScope = scope
        self.journalID = journalID
    }

    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        guard request.operation == .finishReturn,
              let generation = request.journalGeneration,
              generation < Int64.max - 3 else { throw PreparationAuthorityError.staleJournal }
        requests += 1
        let acknowledgedGeneration = requests == 1 ? generation + 3 : generation + 1
        let state = try PreparationAuthorityState(scope: localScope, phase: .local, journalID: journalID,
                                                  journalGeneration: acknowledgedGeneration)
        return try PreparationAuthorityReply(accepted: true, state: state)
    }

    func sendCount() -> Int { requests }
}
