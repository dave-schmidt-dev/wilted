import Darwin
import Foundation
import XCTest
import WiltedProducer
@testable import WiltedMac

/// The launcher against harmless Python stand-ins, never the real worker.
/// Every stand-in ends itself after 20 s, and every wait is for an explicit
/// signal: a byte on a named pipe, or the process exiting.
@MainActor
final class WiltedCloudStartLauncherTests: XCTestCase {
    private let id1 = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
    private let id2 = "1b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
    private let id3 = "2b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
    private let marker = "SECRET-ADDRESS-MARKER"

    private func makeLauncher(_ state: URL, script: String) throws -> WiltedCloudStartLauncher {
        let worker = state.appendingPathComponent("worker.py")
        try Data(("import json, os, signal, sys\nsignal.alarm(20)\n" + script).utf8).write(to: worker)
        let configuration = SubprocessPodcastPipelineRunner.Configuration(
            interpreterURL: URL(fileURLWithPath: "/usr/bin/python3"), workerURL: worker, timeout: 60)
        return WiltedCloudStartLauncher(stateDirectory: state, configuration: configuration, now: { prepareBase })
    }

    /// A named pipe held open both ways, so neither side blocks the other's open.
    private func makePipe(_ url: URL) throws -> Int32 {
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        let descriptor = Darwin.open(url.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        return try XCTUnwrap(descriptor >= 0 ? descriptor : nil)
    }

    private func awaitSignal(_ descriptor: Int32, file: StaticString = #filePath, line: UInt = #line) {
        var events = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(Darwin.poll(&events, 1, 15_000), 1, "no signal from the stand-in", file: file, line: line)
        var byte: UInt8 = 0
        _ = Darwin.read(descriptor, &byte, 1)
    }

    /// The launcher's own thread collects the child; this waits for its record.
    private func awaitExit(_ processID: Int32, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            WiltedCloudStartLauncher.waitForExit(processID, timeout: 30),
            "the stand-in did not exit", file: file, line: line)
    }

    private func mode(_ path: String) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber)?.intValue
    }

    private func launch(
        _ launcher: WiltedCloudStartLauncher, _ extra: [String: Any]
    ) throws -> WiltedCloudStartLaunch {
        let resultPath = try launcher.newResultPath(requestID: id1)
        var request: [String: Any] = [
            "operation": "cloud-start", "protocolVersion": 2, "requestID": id1,
            "resultPath": resultPath.path,
            "prepareRequest": ["schema": 1, "enclosureAddress": "https://example.test/\(marker)"],
        ]
        request.merge(extra) { _, new in new }
        return try launcher.launch(
            request: try JSONSerialization.data(withJSONObject: request),
            resultPath: resultPath, requestID: id1)
    }

    private let report = """
    def report(value):
        descriptor = os.open(request["resultPath"], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.write(descriptor, json.dumps(value).encode())
        os.close(descriptor)

    """

    func testDetachedStartStillSubmitsAfterItsParentLetsGoAndTheNextLaunchReadsIt() throws {
        let state = wiltedTemporaryDirectory("prepare-launcher")
        let launcher = try makeLauncher(state, script: """
        request = json.load(sys.stdin)
        \(report)
        def signal_parent(name):
            with open(request[name], "wb", buffering=0) as pipe:
                pipe.write(b"1")
        signal_parent("readPipe")
        with open(request["goPipe"], "rb", buffering=0) as pipe:
            pipe.read(1)
        report({"ok": True, "requestID": request["requestID"], "state": "started"})
        signal_parent("donePipe")
        """)
        let readURL = state.appendingPathComponent("read.pipe")
        let goURL = state.appendingPathComponent("go.pipe")
        let doneURL = state.appendingPathComponent("done.pipe")
        let read = try makePipe(readURL), go = try makePipe(goURL), done = try makePipe(doneURL)
        defer { for descriptor in [read, go, done] { _ = Darwin.close(descriptor) } }

        let started = try launch(launcher, [
            "readPipe": readURL.path, "goPipe": goURL.path, "donePipe": doneURL.path,
        ])
        awaitSignal(read)
        XCTAssertEqual(getsid(started.processID), started.processID, "setsid makes it its own session")
        XCTAssertNotEqual(getsid(started.processID), getsid(0))
        XCTAssertTrue(launcher.isProcessAlive(started.processID))
        XCTAssertNil(launcher.readResult(at: started.resultPath))
        XCTAssertEqual(mode(launcher.directory.path), 0o700)
        let outputs = try FileManager.default.contentsOfDirectory(
            at: launcher.directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(outputs.map(\.pathExtension).sorted(), ["err", "out"])
        for file in outputs { XCTAssertEqual(mode(file.path), 0o600) }

        // A relaunch neither waits for the old child nor is blocked by it.
        let next = WiltedCloudStartLauncher(
            stateDirectory: state, configuration: launcher.configuration, now: { prepareBase })
        XCTAssertNil(next.readResult(at: started.resultPath))
        XCTAssertTrue(next.resultFiles().isEmpty)

        var byte: UInt8 = 1
        XCTAssertEqual(Darwin.write(go, &byte, 1), 1)
        awaitSignal(done)
        let result = try XCTUnwrap(next.readResult(at: started.resultPath))
        XCTAssertEqual(WiltedCloudPrepareJSON.requestID(in: result), id1)
        XCTAssertEqual(next.resultFiles().map(\.lastPathComponent), [started.resultPath.lastPathComponent])
        awaitExit(started.processID)
        XCTAssertFalse(next.isProcessAlive(started.processID))
        next.removeResult(at: started.resultPath)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: next.directory.path).isEmpty)
    }

    func testARequestLargerThanThePipeBufferArrivesWholeAndNowhereElse() throws {
        let state = wiltedTemporaryDirectory("prepare-launcher-large")
        let launcher = try makeLauncher(state, script: """
        raw = sys.stdin.buffer.read()
        request = json.loads(raw)
        \(report)
        leaked = True
        try:
            os.fstat(request["sentinel"])
        except OSError:
            leaked = False
        exposed = any("\(marker)" in item for item in sys.argv + list(os.environ.values()))
        report({"bytes": len(raw), "leaked": leaked, "exposed": exposed})
        """)
        // A descriptor without close-on-exec, which the child must not receive.
        let plain = Darwin.open("/dev/null", O_RDONLY)
        let sentinel = fcntl(plain, F_DUPFD, 200)
        defer { _ = Darwin.close(plain); _ = Darwin.close(sentinel) }

        let padding = String(repeating: "x", count: 1_048_576)
        let started = try launch(launcher, ["padding": padding, "sentinel": Int(sentinel)])
        XCTAssertEqual(openDescriptors(under: launcher.directory), [], "output files are closed")
        awaitExit(started.processID)
        let data = try XCTUnwrap(launcher.readResult(at: started.resultPath))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertGreaterThan(object["bytes"] as? Int ?? 0, padding.count)
        XCTAssertEqual(object["leaked"] as? Bool, false)
        XCTAssertEqual(object["exposed"] as? Bool, false, "the address is not in arguments or environment")
        for file in try FileManager.default.contentsOfDirectory(
            at: launcher.directory, includingPropertiesForKeys: nil) {
            XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains(marker))
            XCTAssertFalse(file.lastPathComponent.contains(marker))
        }
    }

    private func openDescriptors(under directory: URL) -> [Int32] {
        let prefix = directory.resolvingSymlinksInPath().lastPathComponent
        let parent = directory.deletingLastPathComponent().lastPathComponent
        return (0..<1_024).compactMap { descriptor -> Int32? in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(Int32(descriptor), F_GETPATH, &path) == 0 else { return nil }
            let text = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return text.contains("/\(parent)/\(prefix)/") ? Int32(descriptor) : nil
        }
    }

    func testAChildThatExitsBeforeReadingDoesNotKillTheApp() throws {
        let state = wiltedTemporaryDirectory("prepare-launcher-early")
        let launcher = try makeLauncher(state, script: "sys.exit(3)\n")
        // With the default action a raised SIGPIPE would end this process.
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { _ = signal(SIGPIPE, previous) }
        let started = try launch(launcher, ["padding": String(repeating: "x", count: 1_048_576)])
        let after = signal(SIGPIPE, SIG_DFL)
        XCTAssertNil(after, "the launcher leaves the app's handling alone")
        awaitExit(started.processID)
        XCTAssertNil(launcher.readResult(at: started.resultPath))
        XCTAssertFalse(launcher.isProcessAlive(started.processID))
    }

    func testLaunchReturnsBeforeTheChildReadsItsRequest() throws {
        let state = wiltedTemporaryDirectory("prepare-launcher-slow-reader")
        let goURL = state.appendingPathComponent("go.pipe")
        let doneURL = state.appendingPathComponent("done.pipe")
        let go = try makePipe(goURL), done = try makePipe(doneURL)
        defer { for descriptor in [go, done] { _ = Darwin.close(descriptor) } }
        let launcher = try makeLauncher(state, script: """
        with open("\(goURL.path)", "rb", buffering=0) as pipe:
            pipe.read(1)
        request = json.load(sys.stdin)
        \(report)
        report({"ok": True, "requestID": request["requestID"], "padding": len(request["padding"])})
        with open("\(doneURL.path)", "wb", buffering=0) as pipe:
            pipe.write(b"1")
        """)
        // A launch that waited for the reader would only return once the alarm ended the child.
        let started = try launch(launcher, ["padding": String(repeating: "x", count: 1_048_576)])
        XCTAssertTrue(launcher.isProcessAlive(started.processID), "launch returned with the child still waiting")
        var byte: UInt8 = 1
        XCTAssertEqual(Darwin.write(go, &byte, 1), 1)
        awaitSignal(done)
        let result = try XCTUnwrap(launcher.readResult(at: started.resultPath))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
        XCTAssertEqual(object["padding"] as? Int, 1_048_576)
        awaitExit(started.processID)
    }

    func testAProcessThisAppDidNotStartIsNotAlive() throws {
        let launcher = try makeLauncher(wiltedTemporaryDirectory("prepare-launcher-foreign"), script: "")
        XCTAssertFalse(launcher.isProcessAlive(getppid()))
        XCTAssertFalse(launcher.isProcessAlive(getpid()))
    }

    func testOldLeftoversWithoutAnOpenEntryAreRemoved() throws {
        let state = wiltedTemporaryDirectory("prepare-launcher-leftovers")
        let launcher = try makeLauncher(state, script: "")
        var made: [URL] = []
        for (id, age) in [(id1, 2.0), (id2, 2.0), (id3, 0.0)] {
            let url = try launcher.newResultPath(requestID: id)
            try Data("{}".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: prepareBase.addingTimeInterval(-age * 24 * 60 * 60)], ofItemAtPath: url.path)
            made.append(url)
        }
        launcher.cleanupLeftovers(activeRequestIDs: [id2], now: prepareBase)
        XCTAssertEqual(made.map { FileManager.default.fileExists(atPath: $0.path) }, [false, true, true])
    }
}
