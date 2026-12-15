import Foundation
import XCTest
@testable import WiltedMac

/// Cohere 2B Q4 is installed outside Wilted. The row and the selector read the speech daemon's
/// `capabilities()` reply, strictly, and start no process.
extension WiltedManagedAssetsTests {
    nonisolated private static let cohereModel = "cohere-transcribe-2.0-q4"

    private enum Outcome { case ready, unavailable(WiltedManagedAssets.CohereUnavailableReason) }

    private func outcome(reply: @escaping @Sendable () throws -> [String: Any]) async -> Outcome? {
        let rig = makeRig()
        let assets = WiltedManagedAssets(
            paths: rig.paths, artifacts: rig.artifacts,
            transfer: FixtureTransfer(contents: rig.contents, gate: nil, attempts: TransferAttempts()),
            daemonStatusReader: { _ in try reply() })
        await assets.refresh()
        switch assets.availability(for: .cohere2BQ4) {
        case .ready: return .ready
        case let .cohereUnavailable(reason): return .unavailable(reason)
        default: return nil
        }
    }

    nonisolated private static func capabilities(
        schema: Any? = 1, models: Any? = [cohereModel], runtimeReady: Any? = true,
        assets: Any? = [cohereModel: "installed"]
    ) -> [String: Any] {
        var cohere: [String: Any] = [:]
        if let runtimeReady { cohere["runtime_ready"] = runtimeReady }
        if let assets { cohere["assets"] = assets }
        var out: [String: Any] = ["cohere": cohere]
        if let schema { out["schema"] = schema }
        if let models { out["stt_models"] = models }
        return ["capabilities": out]
    }

    func testCohereRowReflectsDaemonCapabilitiesAndOffersNoDownloadOrRemove() async throws {
        let rig = makeRig()
        func row(_ reply: @escaping @Sendable () throws -> [String: Any]) async throws -> (WiltedManagedAssets.Row, WiltedManagedAssets) {
            let assets = WiltedManagedAssets(
                paths: rig.paths, artifacts: rig.artifacts,
                transfer: FixtureTransfer(contents: rig.contents, gate: nil, attempts: TransferAttempts()),
                daemonStatusReader: { _ in try reply() })
            await assets.refresh()
            return (try XCTUnwrap(assets.rows.first { $0.id == WiltedManagedAssets.cohereID }), assets)
        }
        let cases: [(String, @Sendable () throws -> [String: Any], String)] = [
            ("installed", { Self.capabilities() }, "Installed in shared speech service"),
            ("missing", { Self.capabilities(assets: [Self.cohereModel: "missing"]) }, "Not installed"),
            ("partial", { Self.capabilities(assets: [Self.cohereModel: "partial"]) }, "Partly installed"),
            ("invalid", { Self.capabilities(assets: [Self.cohereModel: "invalid"]) }, "Needs repair"),
            ("old daemon", { ["resident_models": 0] }, "Speech worker update required"),
            ("unreachable", { throw WiltedManagedAssets.DaemonUnreachableError() }, "Speech service not running"),
        ]
        for (name, reply, status) in cases {
            let (cohereRow, _) = try await row(reply)
            XCTAssertEqual(cohereRow.status, status, name)
            XCTAssertFalse(cohereRow.canDownload, name)
            XCTAssertFalse(cohereRow.canCancel, name)
            XCTAssertFalse(cohereRow.canRemove, name)
        }
        // Remove and download are no-ops for it.
        let (_, assets) = try await row { Self.capabilities() }
        await assets.remove(WiltedManagedAssets.cohereID)
        await assets.download(WiltedManagedAssets.cohereID)
        XCTAssertEqual(assets.availability(for: .cohere2BQ4), .ready)
    }

    func testOnlyAWellFormedSchemaOneReplyIsReadAndEverythingElseIsUpdateRequired() async throws {
        let wellFormed = await outcome { Self.capabilities() }
        guard case .ready? = wellFormed else { return XCTFail("a well-formed installed reply is ready: \(String(describing: wellFormed))") }
        for (state, expected) in [("missing", WiltedManagedAssets.CohereUnavailableReason.notInstalled),
                                  ("partial", .partial), ("invalid", .invalid)] {
            let result = await outcome { Self.capabilities(assets: [Self.cohereModel: state]) }
            guard case let .unavailable(reason)? = result else { return XCTFail("\(state) must not be ready") }
            XCTAssertEqual(reason, expected, state)
        }
        let notReady = await outcome { Self.capabilities(runtimeReady: false) }
        guard case let .unavailable(reason)? = notReady else { return XCTFail("runtime not ready must not be ready") }
        XCTAssertEqual(reason, .daemonUpdateRequired)

        let malformed: [(String, [String: Any])] = [
            ("no capabilities", ["resident_models": 0]),
            ("schema 2", Self.capabilities(schema: 2)),
            ("schema missing", Self.capabilities(schema: nil)),
            ("schema as a string", Self.capabilities(schema: "1")),
            ("schema as a boolean", Self.capabilities(schema: true)),
            ("model list missing", Self.capabilities(models: nil)),
            ("model list not a list", Self.capabilities(models: Self.cohereModel)),
            ("model list with a non-string", Self.capabilities(models: [Self.cohereModel, 7])),
            ("model list without Cohere", Self.capabilities(models: ["other-model"])),
            ("runtime_ready as a number", Self.capabilities(runtimeReady: 1)),
            ("runtime_ready as a string", Self.capabilities(runtimeReady: "true")),
            ("runtime_ready missing", Self.capabilities(runtimeReady: nil)),
            ("assets missing", Self.capabilities(assets: nil)),
            ("asset entry missing", Self.capabilities(assets: ["other": "installed"])),
            ("asset state unrecognized", Self.capabilities(assets: [Self.cohereModel: "corrupt"])),
            ("asset state not a string", Self.capabilities(assets: [Self.cohereModel: true])),
        ]
        for (name, reply) in malformed {
            nonisolated(unsafe) let reply = reply
            let result = await outcome { reply }
            guard case let .unavailable(reason)? = result else { XCTFail("\(name) must not be ready"); continue }
            XCTAssertEqual(reason, .daemonUpdateRequired, name)
        }
    }

    /// Settings must probe the daemon the transcription worker will use: the worker inherits
    /// `SPEECH_STACK_STATE_DIR`, so the probe resolves its socket from the same configuration.
    func testTheCapabilitiesProbeDialsTheSocketTheWorkerWillUse() async throws {
        final class Dialed: @unchecked Sendable {
            private let lock = NSLock()
            private var urls: [URL] = []
            func record(_ url: URL) { lock.withLock { urls.append(url) } }
            var all: [URL] { lock.withLock { urls } }
        }
        let rig = makeRig()
        for (environment, expected) in [
            ([:], rig.paths.home.appending(path: "Documents/Projects/speech-stack/.state/speechd.sock").path),
            (["SPEECH_STACK_STATE_DIR": "/tmp/alt-speech-state"], "/tmp/alt-speech-state/speechd.sock"),
        ] as [([String: String], String)] {
            let dialed = Dialed()
            var paths = rig.paths
            paths.environment = environment
            let assets = WiltedManagedAssets(
                paths: paths, artifacts: rig.artifacts,
                transfer: FixtureTransfer(contents: rig.contents, gate: nil, attempts: TransferAttempts()),
                daemonStatusReader: { url in dialed.record(url); return Self.capabilities() })
            await assets.refresh()
            XCTAssertEqual(Set(dialed.all.map(\.path)), [expected], "\(environment)")
        }
    }
}
