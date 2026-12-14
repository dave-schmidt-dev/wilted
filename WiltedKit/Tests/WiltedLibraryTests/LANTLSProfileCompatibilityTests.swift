import Foundation
import Network
import Security
import XCTest
@testable import WiltedLibrary

/// What a build from before the zero-byte fix put on the wire: the raw identity, built here byte for byte
/// as `LANTLSProfile` did then, so mixed-version pairs can be handshaken for real.
enum LegacyTLSProfile {
    static func serverParameters(peers: [LANTLSPeer]) -> NWParameters {
        let (tls, options) = baseOptions()
        for peer in peers {
            sec_protocol_options_add_pre_shared_key(options, dispatchData(peer.psk), dispatchData(peer.identity))
        }
        return parameters(tls)
    }

    static func clientParameters(psk: Data, identity: Data) -> NWParameters {
        let (tls, options) = baseOptions()
        sec_protocol_options_add_pre_shared_key(options, dispatchData(psk), dispatchData(identity))
        let selected = dispatchData(identity)
        sec_protocol_options_set_pre_shared_key_selection_block(
            options, { _, _, complete in complete(selected) }, DispatchQueue(label: "lan-tls-test.legacy-selection"))
        return parameters(tls)
    }

    private static func baseOptions() -> (NWProtocolTLS.Options, sec_protocol_options_t) {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: LANTLSProfile.cipherRaw)!)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_false_start_enabled(options, false)
        sec_protocol_options_set_tls_renegotiation_enabled(options, false)
        return (tls, options)
    }

    private static func parameters(_ tls: NWProtocolTLS.Options) -> NWParameters {
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.includePeerToPeer = false
        return parameters
    }

    private static func dispatchData(_ data: Data) -> __DispatchData {
        data.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
    }
}

/// Mixed-version handshakes: a phone or Mac from before the zero-byte fix against the current profile.
extension LANTLSProfileTests {
    private static let ready = Outcome.ready(version: 0x0303, cipher: 0xCCAC, validated: true)
    private static let tail = Array(repeating: UInt8(0x41), count: 14)
    /// No zero byte: raw on the wire before and after the fix.
    private static let plain = Data([0x41, 0x42] + tail)
    /// A zero first byte (and a later one): still raw, since earlier builds connect with it.
    private static let leadingZero = Data([0, 0x42] + tail.prefix(7) + [0] + tail.prefix(6))
    /// A zero after a non-zero first byte: cut short before the fix, so it is the one encoded form.
    private static let broken = Data([0x41, 0x42] + tail.prefix(7) + [0] + tail.prefix(6))

    private func settle(server: NWParameters, client: NWParameters) async throws -> Outcome {
        let port = try await startListener(using: server)
        return try await connect(port: port, using: client)
    }

    func testTheWireIdentityIsRawUnlessAZeroFollowsANonZeroFirstByte() {
        XCTAssertEqual(LANTLSProfile.wireIdentity(Self.plain), Self.plain)
        XCTAssertEqual(LANTLSProfile.wireIdentity(Self.leadingZero), Self.leadingZero)
        XCTAssertEqual(LANTLSProfile.wireIdentity(Data(count: 16)), Data(count: 16))
        let encoded = LANTLSProfile.wireIdentity(Self.broken)
        XCTAssertEqual(encoded, Data("41424141414141414100414141414141".utf8))
        XCTAssertEqual(encoded.count, 32, "an encoded identity never has a raw identity's 16 bytes")
        XCTAssertFalse(encoded.contains(0))
        XCTAssertEqual(LANTLSProfile.wireIdentity(Data([0x01] + Array(repeating: 0, count: 15))).count, 32)
    }

    func testAPlainIdentityConnectsAcrossVersionsInBothDirections() async throws {
        let psk = peer(1).psk
        let lanPeer = LANTLSPeer(identity: Self.plain, psk: psk)
        let legacyPhone = try await settle(
            server: LANTLSProfile.serverParameters(peers: [lanPeer]),
            client: LegacyTLSProfile.clientParameters(psk: psk, identity: Self.plain))
        let legacyMac = try await settle(
            server: LegacyTLSProfile.serverParameters(peers: [lanPeer]),
            client: LANTLSProfile.clientParameters(psk: psk, identity: Self.plain))
        XCTAssertEqual(legacyPhone, Self.ready, "earlier phone, current Mac")
        XCTAssertEqual(legacyMac, Self.ready, "current phone, earlier Mac")
    }

    func testALeadingZeroIdentityConnectsAcrossVersionsInBothDirections() async throws {
        let psk = peer(2).psk
        let lanPeer = LANTLSPeer(identity: Self.leadingZero, psk: psk)
        let legacyPhone = try await settle(
            server: LANTLSProfile.serverParameters(peers: [lanPeer]),
            client: LegacyTLSProfile.clientParameters(psk: psk, identity: Self.leadingZero))
        let legacyMac = try await settle(
            server: LegacyTLSProfile.serverParameters(peers: [lanPeer]),
            client: LANTLSProfile.clientParameters(psk: psk, identity: Self.leadingZero))
        XCTAssertEqual(legacyPhone, Self.ready, "earlier phone, current Mac")
        XCTAssertEqual(legacyMac, Self.ready, "current phone, earlier Mac")
    }

    /// The documented limit: an identity earlier builds cut short connects only current to current. Each
    /// mixed pair fails the handshake, so the phone falls back to iCloud as it always did.
    func testABrokenIdentityConnectsOnlyWhenBothSidesAreCurrent() async throws {
        let psk = peer(3).psk
        let lanPeer = LANTLSPeer(identity: Self.broken, psk: psk)
        let current = try await settle(
            server: LANTLSProfile.serverParameters(peers: [lanPeer]),
            client: LANTLSProfile.clientParameters(psk: psk, identity: Self.broken))
        let legacyPhone = try await settle(
            server: LANTLSProfile.serverParameters(peers: [lanPeer]),
            client: LegacyTLSProfile.clientParameters(psk: psk, identity: Self.broken))
        let legacyMac = try await settle(
            server: LegacyTLSProfile.serverParameters(peers: [lanPeer]),
            client: LANTLSProfile.clientParameters(psk: psk, identity: Self.broken))
        XCTAssertEqual(current, Self.ready, "current phone, current Mac")
        XCTAssertTrue(legacyPhone == .waiting || legacyPhone == .failed, "earlier phone, current Mac: \(legacyPhone)")
        XCTAssertTrue(legacyMac == .waiting || legacyMac == .failed, "current phone, earlier Mac: \(legacyMac)")
    }

    /// The documented limit: a zero first byte sends an empty identity and the listener answers with its
    /// first key, so a second such phone on one Mac does not connect, before or after the fix.
    func testOnlyTheFirstOfTwoLeadingZeroPhonesConnects() async throws {
        let first = LANTLSPeer(identity: Data([0, 0x42] + Self.tail), psk: peer(4).psk)
        let second = LANTLSPeer(identity: Data([0, 0x43] + Self.tail), psk: peer(5).psk)
        let port = try await startListener(using: LANTLSProfile.serverParameters(peers: [first, second]))
        let firstOutcome = try await connect(port: port, psk: first.psk, identity: first.identity)
        let secondOutcome = try await connect(port: port, psk: second.psk, identity: second.identity)
        XCTAssertEqual(firstOutcome, Self.ready)
        XCTAssertTrue(secondOutcome == .waiting || secondOutcome == .failed, "got \(secondOutcome)")
    }

    func testTheWrongKeyFailsForEveryIdentityShape() async throws {
        for identity in [Self.plain, Self.leadingZero, Self.broken] {
            let mac = LANTLSPeer(identity: identity, psk: peer(6).psk)
            let port = try await startListener(peers: [mac], recorder: Recorder())
            let outcome = try await connect(port: port, psk: peer(7).psk, identity: identity)
            XCTAssertTrue(outcome == .waiting || outcome == .failed, "\(identity as NSData): \(outcome)")
        }
    }
}
