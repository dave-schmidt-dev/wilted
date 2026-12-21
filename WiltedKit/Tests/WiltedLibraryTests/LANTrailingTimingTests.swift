import Foundation
import Network
import WiltedDomain
import XCTest
@testable import WiltedLibrary

/// Trailing-grace tests: the production-default transfer finishes promptly after the file's last byte,
/// and the env-gated timing run records warm 8 MiB trials plus the loopback extra-byte arrival gap.
final class LANTrailingTimingTests: XCTestCase {
    private var scratch: URL!
    private let mebibyte = 1 << 20

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("lan-trailing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let scratch = scratch!
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
    }

    private func peer(_ seed: UInt8) -> LANTLSPeer {
        LANTLSPeer(identity: Data(repeating: seed, count: 16), psk: Data(repeating: seed &+ 100, count: 32))
    }

    private func writeFile(bytes: Int, name: String) throws -> (URL, String) {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15
            for index in words.indices {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                words[index] = state
            }
        }
        let url = scratch.appendingPathComponent(name)
        try data.write(to: url)
        return (url, try MediaHash.sha256(fileAt: url))
    }

    private func offer(_ hash: String, bytes: Int) throws -> LibraryMediaOffer {
        try LibraryMediaOffer(
            entryID: ItemID(rawValue: "item-a"), revisionID: RevisionID(rawValue: "rev-1"), contentHash: hash,
            byteCount: Int64(bytes), mediaType: "audio/mp4", durationSeconds: 60, state: .ready,
            preparation: .init(preparedAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_000))))
    }

    private func startServer(
        peer: LANTLSPeer, file: URL, offer: LibraryMediaOffer
    ) async throws -> (server: LANMediaServer, port: UInt16) {
        let served = LANServedFile(
            fileURL: file, revisionID: offer.revisionID!, contentHash: offer.contentHash, byteCount: offer.byteCount)
        let server = LANMediaServer(
            configuration: .init(binding: .loopback), isHeld: { false }, source: { _ in .ready(served) })
        addTeardownBlock { await server.stop() }
        let port = try await server.start(peers: [peer])
        return (server, try XCTUnwrap(port))
    }

    private func client(port: UInt16, peer: LANTLSPeer, partialDirectory: URL) -> LANMediaClient {
        LANMediaClient(
            endpoints: [.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)], peer: peer,
            partialDirectory: partialDirectory, binding: .loopback)
    }

    private final class Timeline: @unchecked Sendable {
        private let lock = NSLock()
        private var progress: [Int64] = []
        private var lastByteAt: ContinuousClock.Instant?

        func record(_ bytes: Int64, expected: Int64) {
            lock.withLock {
                progress.append(bytes)
                if bytes == expected { lastByteAt = ContinuousClock.now }
            }
        }

        var values: [Int64] { lock.withLock { progress } }

        func idle(since end: ContinuousClock.Instant) -> Duration? {
            lock.withLock { lastByteAt.map { $0.duration(to: end) } }
        }
    }

    private func runTrial(
        port: UInt16, peer: LANTLSPeer, offer: LibraryMediaOffer, partialDirectory: URL
    ) async throws -> (progress: [Int64], idle: Duration) {
        let timeline = Timeline()
        let url = try await client(port: port, peer: peer, partialDirectory: partialDirectory)
            .fetch(offer, from: 0) { timeline.record($0, expected: offer.byteCount) }
        let idle = try XCTUnwrap(timeline.idle(since: .now))
        XCTAssertEqual(try MediaHash.sha256(fileAt: url), offer.contentHash)
        XCTAssertEqual(
            (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value, offer.byteCount)
        return (timeline.values, idle)
    }

    func testAProductionDefaultEightMiBTransferFinishesWithinHalfASecondOfItsLastByte() async throws {
        let size = 8 * mebibyte
        let (file, hash) = try writeFile(bytes: size, name: "prompt")
        let item = try offer(hash, bytes: size)
        let phone = peer(1)
        let (_, port) = try await startServer(peer: phone, file: file, offer: item)

        let result = try await runTrial(
            port: port, peer: phone, offer: item, partialDirectory: scratch.appendingPathComponent("partial-prompt"))
        XCTAssertEqual(result.progress.last, Int64(size))
        XCTAssertEqual(result.progress, result.progress.sorted(), "progress never goes backwards")
        XCTAssertGreaterThan(result.progress.count, 2)
        XCTAssertLessThan(result.idle, .milliseconds(500), "idle after the last byte was \(result.idle)")
    }

    private final class Stamp: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ContinuousClock.Instant?

        func set() { lock.withLock { value = ContinuousClock.now } }
        var instant: ContinuousClock.Instant? { lock.withLock { value } }
    }

    private func measureExtraByteGaps(phone: LANTLSPeer) async throws -> [Double] {
        let size = 64 << 10
        let (file, hash) = try writeFile(bytes: size, name: "gap")
        let item = try offer(hash, bytes: size)
        let served = LANServedFile(
            fileURL: file, revisionID: item.revisionID!, contentHash: item.contentHash, byteCount: item.byteCount)
        let stamp = Stamp()
        let server = LANMediaServer(
            configuration: .init(binding: .loopback), isHeld: { false }, source: { _ in .ready(served) })
        addTeardownBlock { await server.stop() }
        server.pastEnd = { _ in
            stamp.set()
            return LANMediaServer.PastEndBytes(data: Data([0xEE]), delay: 0)
        }
        let startedPort = try await server.start(peers: [phone])
        let port = try XCTUnwrap(startedPort)
        var gaps: [Double] = []
        for index in 0..<3 {
            let phoneClient = client(port: port, peer: phone, partialDirectory: scratch.appendingPathComponent("gap-\(index)"))
            do {
                _ = try await phoneClient.fetch(item, from: 0) { _ in }
                XCTFail("the extra byte was not rejected")
            } catch {
                XCTAssertEqual(error as? LANMediaError, .protocolViolation)
            }
            let started = try XCTUnwrap(stamp.instant)
            gaps.append(seconds(started.duration(to: .now)))
        }
        return gaps
    }

    func testTrailingTimingEvidenceAtTheProductionDefault() async throws {
        guard ProcessInfo.processInfo.environment["WILTED_LAN_TIMING"] == "1" else {
            throw XCTSkip("set WILTED_LAN_TIMING=1 to write .logs/lan-trailing-timing.txt")
        }
        let size = 8 * mebibyte
        let (file, hash) = try writeFile(bytes: size, name: "timing")
        let item = try offer(hash, bytes: size)
        let phone = peer(1)
        let (_, port) = try await startServer(peer: phone, file: file, offer: item)

        _ = try await runTrial(
            port: port, peer: phone, offer: item, partialDirectory: scratch.appendingPathComponent("partial-warm"))
        var trials: [Double] = []
        for index in 1...3 {
            let result = try await runTrial(
                port: port, peer: phone, offer: item, partialDirectory: scratch.appendingPathComponent("partial-\(index)"))
            trials.append(seconds(result.idle))
        }
        let triples = trials.sorted()
        let median = triples[triples.count / 2]
        let gaps = try await measureExtraByteGaps(phone: phone)
        let sortedGaps = gaps.sorted()
        let gapMedian = sortedGaps[sortedGaps.count / 2]

        let lines = [
            "LAN trailing timing at production default (LANDeadlines.standard.trailingByte = \(LANDeadlines.standard.trailingByte) s)",
            "8 MiB warm loopback trials, idle from last byte to fetch return:",
            "trial 1: \(format(trials[0])) s",
            "trial 2: \(format(trials[1])) s",
            "trial 3: \(format(trials[2])) s",
            "median: \(format(median)) s",
            "server last-send to extra-byte arrival gap (loopback, median of \(gaps.count)):",
            "gaps: \(gaps.map(format).joined(separator: ", ")) s",
            "median gap: \(format(gapMedian)) s",
        ]
        let logs = repositoryRoot().appendingPathComponent(".logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: logs.appendingPathComponent("lan-trailing-timing.txt"), options: .atomic)
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private func format(_ seconds: Double) -> String {
        String(format: "%.4f", seconds)
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
