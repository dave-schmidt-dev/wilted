import Darwin
import Foundation
import XCTest
@testable import WiltedProducer

final class BackgroundWorkerLeaseTests: XCTestCase {
    private let fixtureEnvironmentKey = "WILTED_WORKER_LEASE_OWNER_FIXTURE_ROOT"

    private struct SyntheticProcessIdentity: Codable, Equatable {
        let processID: Int32
        let processGroup: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    private final class InterlockRaceResults: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [BackgroundWorkerLease.Token] = []
        private var busyResults: [Bool] = []
        private var failures = 0

        func add(_ token: BackgroundWorkerLease.Token?) {
            lock.withLock {
                if let token { tokens.append(token) } else { failures += 1 }
            }
        }

        func addBusyResult(_ result: Result<Bool, Error>) {
            lock.withLock {
                switch result {
                case .success(let busy): busyResults.append(busy)
                case .failure: failures += 1
                }
            }
        }

        func addFailure() { lock.withLock { failures += 1 } }

        var tokenSnapshot: [BackgroundWorkerLease.Token] { lock.withLock { tokens } }
        var busySnapshot: [Bool] { lock.withLock { busyResults } }
        var failureCount: Int { lock.withLock { failures } }
    }

    func testLeaseRemainsBusyUntilChildGroupExits() throws {
        guard ProcessInfo.processInfo.environment[fixtureEnvironmentKey] == nil else { return }
        let root = try makeRoot()
        defer { BackgroundWorkerLease.resetConfigurationForTesting(); try? FileManager.default.removeItem(at: root) }
        BackgroundWorkerLease.configure(directory: root)

        var child: Process?
        var token: BackgroundWorkerLease.Token?
        defer {
            if let child, child.isRunning { child.terminate(); child.waitUntilExit() }
            BackgroundWorkerLease.finish(token)
        }
        let launchedChild = Process()
        child = launchedChild
        launchedChild.executableURL = URL(fileURLWithPath: "/bin/sleep")
        launchedChild.arguments = ["30"]
        launchedChild.standardInput = FileHandle.nullDevice
        launchedChild.standardOutput = FileHandle.nullDevice
        launchedChild.standardError = FileHandle.nullDevice
        try launchedChild.run()
        token = try XCTUnwrap(try BackgroundWorkerLease.publish(for: launchedChild))

        XCTAssertEqual(getpgid(launchedChild.processIdentifier), launchedChild.processIdentifier)
        XCTAssertNotEqual(getpgid(launchedChild.processIdentifier), getpgrp())
        XCTAssertTrue(try BackgroundWorkerLease.isBusy(in: root))

        // The normal finish path must retain a live generation record.
        BackgroundWorkerLease.finish(token)
        XCTAssertTrue(try BackgroundWorkerLease.isBusy(in: root))

        launchedChild.terminate()
        launchedChild.waitUntilExit()
        XCTAssertFalse(try BackgroundWorkerLease.isBusy(in: root))
    }

    func testOwnerExitLeavesLeaseUntilOrphanedDescendantExits() throws {
        guard ProcessInfo.processInfo.environment[fixtureEnvironmentKey] == nil else { return }
        let root = try makeRoot()
        defer { cleanupFixtureGroup(in: root); BackgroundWorkerLease.resetConfigurationForTesting(); try? FileManager.default.removeItem(at: root) }
        let descendantFile = root.appendingPathComponent("descendant.pid")
        let workerFile = root.appendingPathComponent("worker.pid")
        let descendantIdentityFile = root.appendingPathComponent("descendant.identity")
        let workerIdentityFile = root.appendingPathComponent("worker.identity")

        let owner = Process()
        owner.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        owner.arguments = [
            "xctest",
            "-XCTest",
            "WiltedProducerTests.BackgroundWorkerLeaseTests/testLeaseOwnerExitFixture",
            Bundle(for: BackgroundWorkerLeaseTests.self).bundleURL.path
        ]
        var environment = ProcessInfo.processInfo.environment
        environment[fixtureEnvironmentKey] = root.path
        owner.environment = environment
        owner.standardOutput = FileHandle.nullDevice
        owner.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        owner.terminationHandler = { _ in exited.signal() }
        try owner.run()
        guard exited.wait(timeout: .now() + 30) == .success else {
            if owner.isRunning { owner.terminate(); owner.waitUntilExit() }
            XCTFail("synthetic lease owner did not exit")
            return
        }
        owner.waitUntilExit()
        guard owner.terminationStatus == 0 else {
            return XCTFail("Synthetic lease owner failed with exit code \(owner.terminationStatus)")
        }

        let workerPID = try waitForPID(at: workerFile)
        let descendantPID = try waitForPID(at: descendantFile)
        let workerIdentity = try readIdentity(at: workerIdentityFile)
        let descendantIdentity = try readIdentity(at: descendantIdentityFile)
        XCTAssertEqual(workerIdentity.processID, workerPID)
        XCTAssertEqual(descendantIdentity.processID, descendantPID)
        XCTAssertEqual(descendantIdentity.processGroup, workerPID)
        XCTAssertTrue(try BackgroundWorkerLease.isBusy(in: root), "owner exit must not clear a live worker group")
        XCTAssertTrue(try BackgroundWorkerLease.isBusy(in: root), "recovery must stay blocked on the same group")

        // Kill only the recorded worker leader; its descendant must keep the group leased.
        if currentIdentity(workerPID) == workerIdentity { _ = kill(workerPID, SIGKILL) }
        XCTAssertTrue(waitForProcessExit(workerPID), "the synthetic worker leader should exit")
        XCTAssertEqual(currentIdentity(descendantPID), descendantIdentity)
        XCTAssertTrue(try BackgroundWorkerLease.isBusy(in: root), "the descendant keeps its leader's group alive")

        // The remaining process is from the fixture's own recorded group.
        if currentIdentity(descendantPID) == descendantIdentity { _ = kill(descendantPID, SIGTERM) }
        XCTAssertTrue(waitUntilDrained(root), "the lease should clear after the worker group exits")
    }

    /// Invoked only by the isolated child test process above.
    func testLeaseOwnerExitFixture() throws {
        guard let rootPath = ProcessInfo.processInfo.environment[fixtureEnvironmentKey] else { return }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        BackgroundWorkerLease.configure(directory: root)
        let descendantFile = root.appendingPathComponent("descendant.pid")
        let workerFile = root.appendingPathComponent("worker.pid")
        let descendantIdentityFile = root.appendingPathComponent("descendant.identity")
        let workerIdentityFile = root.appendingPathComponent("worker.identity")

        let input = Pipe()
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: "/bin/sh")
        worker.arguments = ["-c", "IFS= read -r _; /bin/sleep 30 & echo $! > \"$1\"; wait", "lease-fixture", descendantFile.path]
        worker.standardInput = input
        worker.standardOutput = FileHandle.nullDevice
        worker.standardError = FileHandle.nullDevice
        do {
            try worker.run()
            try input.fileHandleForReading.close()
            guard (try? BackgroundWorkerLease.publish(for: worker)) != nil else { Darwin._exit(2) }
            try writeIdentity(try processIdentity(worker.processIdentifier), to: workerIdentityFile)
            try input.fileHandleForWriting.write(contentsOf: Data("start\n".utf8))
            try input.fileHandleForWriting.close()
            let descendantPID = try waitForPID(at: descendantFile)
            try writeIdentity(try processIdentity(descendantPID), to: descendantIdentityFile)
            try "\(worker.processIdentifier)".write(to: workerFile, atomically: true, encoding: .utf8)
            // Simulate owner-process loss without running any lease cleanup.
            Darwin._exit(0)
        } catch {
            if worker.isRunning { worker.terminate(); worker.waitUntilExit() }
            if let identity = try? readIdentity(at: descendantIdentityFile),
               currentIdentity(identity.processID) == identity {
                _ = kill(identity.processID, SIGKILL)
            }
            Darwin._exit(3)
        }
    }

    func testUnregisteredUnrelatedProcessDoesNotBlockRecovery() throws {
        guard ProcessInfo.processInfo.environment[fixtureEnvironmentKey] == nil else { return }
        let root = try makeRoot()
        defer { BackgroundWorkerLease.resetConfigurationForTesting(); try? FileManager.default.removeItem(at: root) }
        BackgroundWorkerLease.configure(directory: root)

        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        unrelated.standardInput = FileHandle.nullDevice
        unrelated.standardOutput = FileHandle.nullDevice
        unrelated.standardError = FileHandle.nullDevice
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate(); unrelated.waitUntilExit() } }

        XCTAssertFalse(try BackgroundWorkerLease.isBusy(in: root))
        XCTAssertEqual(kill(unrelated.processIdentifier, 0), 0, "the check must not signal an unrelated process")
    }

    func testUnrelatedFileIsIgnoredButAnUnreadableWorkerGenerationStillBlocksRecovery() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(".background-worker-leases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let unrelated = directory.appendingPathComponent("notes.lease")
        try Data("notes".utf8).write(to: unrelated)
        XCTAssertFalse(try BackgroundWorkerLease.isBusy(in: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))

        let receipt = directory.appendingPathComponent("\(UUID().uuidString.lowercased()).lease")
        try Data("incomplete".utf8).write(to: receipt)
        XCTAssertThrowsError(try BackgroundWorkerLease.isBusy(in: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.path))
    }

    func testConcurrentSameProcessLeaseAccessDoesNotTripNonblockingFlock() throws {
        guard ProcessInfo.processInfo.environment[fixtureEnvironmentKey] == nil else { return }
        let root = try makeRoot()
        defer { BackgroundWorkerLease.resetConfigurationForTesting(); try? FileManager.default.removeItem(at: root) }
        BackgroundWorkerLease.configure(directory: root)

        let children = try (0..<6).map { _ -> Process in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["30"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }
        var tokens: [BackgroundWorkerLease.Token] = []
        defer {
            for child in children where child.isRunning { child.terminate(); child.waitUntilExit() }
            tokens.forEach { BackgroundWorkerLease.finish($0) }
        }

        let concurrentResults = InterlockRaceResults()
        let firstToken = try XCTUnwrap(try BackgroundWorkerLease.publish(for: children[0]))
        tokens.append(firstToken)
        var operations: [@Sendable () -> Void] = []
        for child in children.dropFirst() {
            operations.append {
                do { concurrentResults.add(try BackgroundWorkerLease.publish(for: child)) }
                catch { concurrentResults.addFailure() }
            }
        }
        for _ in 0..<8 {
            operations.append {
                concurrentResults.addBusyResult(Result { try BackgroundWorkerLease.isBusy(in: root) })
            }
        }
        XCTAssertTrue(runTogether(operations), "lease operations should finish within the bounded test window")
        tokens.append(contentsOf: concurrentResults.tokenSnapshot)
        XCTAssertEqual(concurrentResults.failureCount, 0, "same-process publishers must not see each other's flock")
        XCTAssertTrue(concurrentResults.busySnapshot.allSatisfy { $0 }, "the seeded worker keeps each read busy")
        XCTAssertEqual(tokens.count, children.count)

        let sentinel = Process()
        sentinel.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sentinel.arguments = ["30"]
        sentinel.standardInput = FileHandle.nullDevice
        sentinel.standardOutput = FileHandle.nullDevice
        sentinel.standardError = FileHandle.nullDevice
        try sentinel.run()
        defer { if sentinel.isRunning { sentinel.terminate(); sentinel.waitUntilExit() } }
        let sentinelToken = try XCTUnwrap(try BackgroundWorkerLease.publish(for: sentinel))
        tokens.append(sentinelToken)
        for child in children where child.isRunning { child.terminate(); child.waitUntilExit() }

        let finishResults = InterlockRaceResults()
        operations = []
        for token in tokens.dropLast() { operations.append { BackgroundWorkerLease.finish(token) } }
        for _ in 0..<8 {
            operations.append {
                finishResults.addBusyResult(Result { try BackgroundWorkerLease.isBusy(in: root) })
            }
        }
        XCTAssertTrue(runTogether(operations), "finish and busy reads should complete within the bounded test window")
        XCTAssertEqual(finishResults.failureCount, 0)
        XCTAssertTrue(finishResults.busySnapshot.allSatisfy { $0 })
        let leaseFiles = try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent(".background-worker-leases", isDirectory: true),
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "lease" }
        XCTAssertEqual(leaseFiles.count, 1, "all drained generations should finish while the sentinel remains live")

        sentinel.terminate()
        sentinel.waitUntilExit()
        BackgroundWorkerLease.finish(sentinelToken)
        XCTAssertFalse(try BackgroundWorkerLease.isBusy(in: root))
    }

    private func makeRoot() throws -> URL {
        let root = OwnedTestTemp.root.appendingPathComponent("worker-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func runTogether(_ operations: [@Sendable () -> Void]) -> Bool {
        let start = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        for operation in operations {
            finished.enter()
            DispatchQueue.global().async {
                start.wait()
                operation()
                finished.leave()
            }
        }
        for _ in operations { start.signal() }
        return finished.wait(timeout: .now() + 10) == .success
    }

    private func waitForPID(at file: URL) throws -> Int32 {
        for _ in 0..<250 {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 {
                return pid
            }
            usleep(20_000)
        }
        throw NSError(domain: "BackgroundWorkerLeaseTests", code: 1)
    }

    private func waitUntilDrained(_ root: URL) -> Bool {
        for _ in 0..<250 {
            if let busy = try? BackgroundWorkerLease.isBusy(in: root), !busy { return true }
            usleep(20_000)
        }
        return false
    }

    private func waitForProcessExit(_ pid: Int32) -> Bool {
        for _ in 0..<250 {
            errno = 0
            if getpgid(pid) == -1, errno == ESRCH { return true }
            usleep(20_000)
        }
        return false
    }

    private func cleanupFixtureGroup(in root: URL) {
        for name in ["descendant.identity", "worker.identity"] {
            if let identity = try? readIdentity(at: root.appendingPathComponent(name)),
               currentIdentity(identity.processID) == identity {
                _ = kill(identity.processID, SIGKILL)
            }
        }
        _ = waitUntilDrained(root)
    }

    private func processIdentity(_ pid: Int32) throws -> SyntheticProcessIdentity {
        guard let identity = currentIdentity(pid) else {
            throw NSError(domain: "BackgroundWorkerLeaseTests", code: 2)
        }
        return identity
    }

    private func currentIdentity(_ pid: Int32) -> SyntheticProcessIdentity? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return SyntheticProcessIdentity(processID: pid, processGroup: Int32(info.pbi_pgid),
                                        startSeconds: info.pbi_start_tvsec,
                                        startMicroseconds: info.pbi_start_tvusec)
    }

    private func readIdentity(at file: URL) throws -> SyntheticProcessIdentity {
        let data = try Data(contentsOf: file)
        return try JSONDecoder().decode(SyntheticProcessIdentity.self, from: data)
    }

    private func writeIdentity(_ identity: SyntheticProcessIdentity, to file: URL) throws {
        try JSONEncoder().encode(identity).write(to: file, options: .atomic)
    }

}
