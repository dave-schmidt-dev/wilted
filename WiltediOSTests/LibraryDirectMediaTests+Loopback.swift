import CryptoKit
import Foundation
import Network
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// M3 test 3 (PM-2, SR-1): the iOS TLS stack runs a real PSK handshake against `LANMediaServer` on loopback.
extension LibraryDirectMediaTests {
    // MARK: M3 test 3: a real TLS-PSK transfer over loopback

    func testARealTLSPSKLoopbackHandshakeAndTenMegabyteTransferAdoptsAgainstAnAvailableOffer() async throws {
        let size = 10 * 1_048_576
        var data = Data(count: size)
        data.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15
            for index in words.indices {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                words[index] = state
            }
        }
        // About one phone in 16 has an identity the TLS stack once cut short (a zero byte after a non-zero
        // first byte), which now goes on the wire encoded; always use one, so the case that broke is the case
        // this transfer proves.
        let key = try phoneKey(identity: { $0.first != 0 && $0.dropFirst().contains(0) })
        try await assertRealTransfer(of: data, named: "ten-megabytes", phoneKey: key)
    }

    /// The identity most phones have (no zero byte) still goes on the wire raw and transfers for real.
    func testARealTLSPSKLoopbackTransferWithAnIdentitySentRawAdopts() async throws {
        let key = try phoneKey(identity: { !$0.contains(0) })
        try await assertRealTransfer(of: payload, named: "raw-identity", phoneKey: key)
    }

    /// Serves `data` from a loopback Mac paired with `key`, requests it, and checks it arrived directly.
    private func assertRealTransfer(of data: Data, named name: String, phoneKey key: LANKeyAgreementKey) async throws {
        let file = scratch.appendingPathComponent(name)
        try data.write(to: file)
        let target = try offer(state: .available, data: data)
        let (port, served, serverPeer) = try await startLoopbackMac(serving: file, target: target, phoneKey: key)
        let real = DirectFakeLocator(.found([.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)]))

        try seedDirect(offers: [target])
        let model = makeModel(direct: false)
        let peerProbe = LoopbackPeerProbe(expected: serverPeer)
        model.directState.environment = LibraryDirectEnvironment(
            locator: real, phoneKey: { key },
            makeSource: { connection in
                peerProbe.record(connection.peer)
                return LANMediaClient(endpoints: connection.endpoints, peer: connection.peer,
                                      partialDirectory: connection.partialDirectory, binding: .loopback,
                                      onPhase: connection.onPhase)
            }, scheduler: nil)
        model.performMediaAction(.request, entryID: entryA)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(20))
        while model.mediaState(for: entryA) != .onPhone {
            let observedCauses = causes(model)
            if let cause = observedCauses.first {
                model.performMediaAction(.cancel, entryID: entryA)
                XCTFail("Real TLS-PSK transfer fell back to iCloud: \(cause); client pairing matched server: \(peerProbe.matched)")
                return
            }
            if clock.now >= deadline {
                model.performMediaAction(.cancel, entryID: entryA)
                XCTFail("Real TLS-PSK transfer did not finish within 20 seconds; client pairing matched server: \(peerProbe.matched)")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        await model.waitForMedia(entryID: entryA)

        XCTAssertEqual(model.mediaState(for: entryA), .onPhone, notice(model))
        XCTAssertEqual(counter.serverCalls, 0)
        XCTAssertTrue(causes(model).isEmpty, "\(causes(model))")
        XCTAssertTrue(peerProbe.matched, "The phone's derived TLS peer must match the loopback Mac peer.")
        XCTAssertEqual(served.requests.count, 1)
        let played = await model.verifiedCachedMedia(entryA, token: model.commandState.token)
        let cachedFile = try XCTUnwrap(played?.url)
        XCTAssertEqual(try MediaHash.sha256(fileAt: cachedFile), target.contentHash)
        XCTAssertEqual(played?.preparation?.offer.state, .available)
    }

    func testARealHandshakeWithADifferentPairingFactFallsBackToICloud() async throws {
        let file = scratch.appendingPathComponent("served")
        try payload.write(to: file)
        let target = try offer(state: .available)
        let (port, _, _) = try await startLoopbackMac(serving: file, target: target)
        let real = DirectFakeLocator(.found([.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)]))
        try seedDirect(macDeviceID: "some-other-mac")
        let model = makeModel(direct: false)
        let key = phoneKey
        model.directState.environment = LibraryDirectEnvironment(
            locator: real, phoneKey: { key },
            makeSource: { connection in
                LANMediaClient(endpoints: connection.endpoints, peer: connection.peer,
                               partialDirectory: connection.partialDirectory, binding: .loopback, onPhase: connection.onPhase)
            }, scheduler: nil)
        try await expectFallback(.handshakeFailed, model)
    }

    /// A Mac-side server on loopback with the key the Mac derives on its own from the pairing facts
    /// (owner token, `LibraryPublication.writerDeviceID`, the phone's device id).
    private func startLoopbackMac(
        serving file: URL, target: LibraryMediaOffer, phoneKey: LANKeyAgreementKey? = nil
    ) async throws -> (UInt16, LoopbackRequests, LANTLSPeer) {
        let phoneKey = phoneKey ?? self.phoneKey
        let psk = try LANPairingKey.derive(
            ownKey: macKey, peerPublicKey: phoneKey.publicKey, ownerBindingTag: owner, macDeviceID: "mac",
            phoneDeviceID: "phone", macPublicKey: macKey.publicKey, phonePublicKey: phoneKey.publicKey)
        let peer = LANTLSPeer(identity: LANPairingKey.identity(phonePublicKey: phoneKey.publicKey), psk: psk)
        let requests = LoopbackRequests()
        let served = LANServedFile(
            fileURL: file, revisionID: target.revisionID!, contentHash: target.contentHash, byteCount: target.byteCount)
        let lan = LANMediaServer(
            configuration: .init(binding: .loopback), isHeld: { false },
            source: { request in requests.add(request); return .ready(served) })
        addTeardownBlock { await lan.stop() }
        let port = try await lan.start(peers: [peer])
        return (try XCTUnwrap(port), requests, peer)
    }

    /// A fresh phone key whose 16-byte TLS identity satisfies `shape`.
    private func phoneKey(identity shape: (Data) -> Bool) throws -> LANKeyAgreementKey {
        let found = (0..<5_000).lazy.map { _ in LANKeyAgreementKey() }
            .first { shape(LANPairingKey.identity(phonePublicKey: $0.publicKey)) }
        return try XCTUnwrap(found, "no phone key with that identity shape turned up")
    }
}

private final class LoopbackRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [LANMediaRequest] = []
    var requests: [LANMediaRequest] { lock.withLock { seen } }
    func add(_ request: LANMediaRequest) { lock.withLock { seen.append(request) } }
}

private final class LoopbackPeerProbe: @unchecked Sendable {
    private let expected: LANTLSPeer
    private let lock = NSLock()
    private var didMatch = false

    init(expected: LANTLSPeer) { self.expected = expected }

    var matched: Bool { lock.withLock { didMatch } }

    func record(_ actual: LANTLSPeer) {
        lock.withLock { didMatch = actual.identity == expected.identity && actual.psk == expected.psk }
    }
}
