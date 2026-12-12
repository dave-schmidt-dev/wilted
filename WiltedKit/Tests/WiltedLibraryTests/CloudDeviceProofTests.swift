import CryptoKit
import Foundation
import XCTest
@testable import WiltedLibrary

final class CloudDeviceProofTests: XCTestCase {
    func testDeviceProofUsesCanonicalBodyDigestAndCryptoKitEd25519() throws {
        let scope = try makeScope()
        let keyStore = TestDeviceKeyStore(deviceID: "mac-fixture-owner")
        let body = Data(#"{"operation":"status"}"#.utf8)
        let proof = try CloudDeviceProof.sign(scope: scope, route: "/v1/preparation/status", body: body,
                                              keyStore: keyStore, now: 1_765_000_000,
                                              nonce: String(repeating: "A", count: 43))
        let proofBytes = try XCTUnwrap(Self.decodeBase64URL(proof.headerValue()))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: proofBytes) as? [String: Any])
        let signature = try XCTUnwrap(Self.decodeBase64URL(try XCTUnwrap(decoded["signature"] as? String)))
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: keyStore.publicKey())
        XCTAssertEqual(decoded["bodySHA256"] as? String, Self.sha256(body))
        XCTAssertEqual(decoded["range"] as? String, "-")
        XCTAssertEqual(decoded["origin"] as? String, CloudDeviceProof.origin)
        XCTAssertEqual(decoded["route"] as? String, "/v1/preparation/status")
        XCTAssertTrue(publicKey.isValidSignature(signature, for: proof.signingBytes()))
        XCTAssertEqual(String(decoding: proof.signingBytes(), as: UTF8.self),
                       "wilted-device-proof-v1\nPOST\nhttps://cloud.synthetic.invalid\n/v1/preparation/status\n\(Self.sha256(body))\n-\n1\nmac-fixture-owner\nowner-fixture\nproject-fixture\nmac-fixture-a\nfeed-fixture-a\n0\n\(String(repeating: "A", count: 43))\n1765000030")
    }

    func testRangeBoundsAreSignedInt64SafeAndCanonical() throws {
        XCTAssertEqual(try CloudDeviceProof.canonicalRange("bytes=9223372036854775807-9223372036854775807"),
                       "bytes=9223372036854775807-9223372036854775807")
        for value in ["bytes=01-2", "bytes=0-1048576", "bytes=0-9223372036854775808",
                      "bytes=0-999999999999999999999999", "bytes=4-3", "bytes=-4", "bytes=0-1,3-4"] {
            XCTAssertThrowsError(try CloudDeviceProof.canonicalRange(value))
        }
        XCTAssertEqual(try CloudDeviceProof.canonicalRange(nil), "-")
    }

    private func makeScope() throws -> PreparationAuthorityScope {
        try PreparationAuthorityScope(ownerID: "owner-fixture", projectID: "project-fixture",
                                      producerID: "mac-fixture-a", feedID: "feed-fixture-a", epoch: 0)
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        let normalized = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: normalized + String(repeating: "=", count: (4 - normalized.count % 4) % 4))
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class TestDeviceKeyStore: CloudDeviceKeyStore, @unchecked Sendable {
    let deviceID: String
    private let privateKey = Curve25519.Signing.PrivateKey()

    init(deviceID: String) { self.deviceID = deviceID }
    func publicKey() throws -> Data { privateKey.publicKey.rawRepresentation }
    func sign(_ message: Data) throws -> Data { try privateKey.signature(for: message) }
}
