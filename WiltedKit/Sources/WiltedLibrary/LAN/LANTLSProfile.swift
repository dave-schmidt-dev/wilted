import Foundation
import Network
import Security

/// Why the TLS profile was refused. Callers treat every case as "do not talk to this peer".
public enum LANTLSError: Error, Equatable, Sendable {
    /// A PSK that is not 32 bytes, an identity that is not 16 bytes, no allowed phones, or a duplicate identity.
    case invalidProfile
    /// The connection negotiated something other than TLS 1.2 with the one allowed cipher suite.
    case unexpectedNegotiation
}

/// One allowed phone, as the Mac's listener knows it.
public struct LANTLSPeer: Sendable, Equatable {
    public let identity: Data
    public let psk: Data

    public init(identity: Data, psk: Data) {
        self.identity = identity
        self.psk = psk
    }
}

/// The TLS options for direct LAN transfers: TLS 1.2 ECDHE-PSK with ChaCha20-Poly1305 and nothing else,
/// adapted from Scarecrow's nearby profile. The spike (docs/lan-transport-spike-2026-11-02.md) found
/// TLS 1.3 external PSK unusable on this OS and one multi-key listener able to serve several phones.
///
/// A failed handshake shows on the client as `NWConnection.State.waiting`, not `.failed` (a wrong key gave
/// `-9820 bad MAC`). Callers must treat `.waiting` before `.ready` as a failure and cancel at once; waiting
/// for the retry would hang. Every ready connection must still pass `validate(metadata:)`.
///
/// The TLS stack treats a TLS 1.2 PSK identity as a C string: it sends the bytes before the first zero.
/// `wireIdentity(_:)` therefore keeps the raw 16 bytes, as every earlier build sent them, unless the first
/// byte is non-zero and a later byte is zero. That identity arrived cut short and the listener refused it
/// (about one phone in 16), so it alone goes as 32 lowercase hex characters, a length no raw identity has.
///
/// Interoperability limits:
/// - A phone with an encoded identity connects directly only when the phone and the Mac both run a build
///   with this rule. Against an earlier build it fails the handshake, as it always did, and uses iCloud.
/// - An identity whose first byte is zero goes on the wire empty, and the listener answers it with its
///   first key. It connects only when that phone's key is the listener's first, which a one-phone Mac
///   always is (about one phone in 256; unchanged here so those pairs keep working across versions).
public enum LANTLSProfile {
    public static let versionRaw: UInt16 = 0x0303
    /// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256.
    public static let cipherRaw: UInt16 = 0xCCAC

    /// Options for the Mac's listener: one pre-shared key per allowed phone, selected by the identity the
    /// client sends. The key set is fixed when the listener starts, so a change restarts the listener.
    public static func serverParameters(peers: [LANTLSPeer]) throws -> NWParameters {
        guard !peers.isEmpty, Set(peers.map(\.identity)).count == peers.count else { throw LANTLSError.invalidProfile }
        let (tls, options) = try baseOptions()
        for peer in peers {
            try check(psk: peer.psk, identity: peer.identity)
            let wire = wireIdentity(peer.identity)
            sec_protocol_options_add_pre_shared_key(options, dispatchData(peer.psk), dispatchData(wire))
        }
        return parameters(tls)
    }

    /// Options for the phone's connection: its one key, and the identity it answers with whatever the
    /// server hints.
    public static func clientParameters(psk: Data, identity: Data) throws -> NWParameters {
        try check(psk: psk, identity: identity)
        let (tls, options) = try baseOptions()
        let wire = wireIdentity(identity)
        sec_protocol_options_add_pre_shared_key(options, dispatchData(psk), dispatchData(wire))
        let selected = dispatchData(wire)
        sec_protocol_options_set_pre_shared_key_selection_block(
            options, { _, _, complete in complete(selected) }, DispatchQueue(label: "com.zerodelta.wilted.lan.psk-selection"))
        return parameters(tls)
    }

    /// Fails closed unless the connection negotiated TLS 1.2 and the one allowed cipher suite. Call on
    /// every connection, both sides, once it is ready.
    public static func validate(metadata: NWProtocolTLS.Metadata?) throws {
        guard let metadata else { throw LANTLSError.unexpectedNegotiation }
        let security = metadata.securityProtocolMetadata
        try validate(
            version: sec_protocol_metadata_get_negotiated_tls_protocol_version(security).rawValue,
            cipher: sec_protocol_metadata_get_negotiated_tls_ciphersuite(security).rawValue)
    }

    /// The pure check behind `validate(metadata:)`.
    public static func validate(version: UInt16, cipher: UInt16) throws {
        guard version == versionRaw, cipher == cipherRaw else { throw LANTLSError.unexpectedNegotiation }
    }

    /// The identity as both sides put it on the wire: the raw bytes, or 32 lowercase hex characters when a
    /// zero byte after a non-zero first byte would cut it short. Raw identities are 16 bytes, so the two
    /// forms never collide. The server key list, the client key list and the selection block all use it.
    static func wireIdentity(_ identity: Data) -> Data {
        guard let first = identity.first, first != 0, identity.dropFirst().contains(0) else { return identity }
        return Data(identity.map { String(format: "%02x", $0) }.joined().utf8)
    }

    // MARK: Internals

    private static func baseOptions() throws -> (NWProtocolTLS.Options, sec_protocol_options_t) {
        guard let cipher = tls_ciphersuite_t(rawValue: cipherRaw) else { throw LANTLSError.invalidProfile }
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, cipher)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_false_start_enabled(options, false)
        sec_protocol_options_set_tls_renegotiation_enabled(options, false)
        return (tls, options)
    }

    private static func parameters(_ tls: NWProtocolTLS.Options) -> NWParameters {
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        // Infrastructure Wi-Fi only: AWDL would slow the link and widen who can reach the listener.
        parameters.includePeerToPeer = false
        return parameters
    }

    private static func check(psk: Data, identity: Data) throws {
        guard psk.count == LANPairingKey.pskByteCount, identity.count == LANPairingKey.identityByteCount else {
            throw LANTLSError.invalidProfile
        }
    }

    private static func dispatchData(_ data: Data) -> __DispatchData {
        data.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
    }
}
