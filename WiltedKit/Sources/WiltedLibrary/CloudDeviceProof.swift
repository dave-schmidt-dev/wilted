import CryptoKit
import Foundation

/// Encodes the closed, signed request proof shared with Server/proof.py.
struct CloudDeviceProof: CustomDebugStringConvertible, CustomStringConvertible, Encodable, Sendable {
    static let origin = "https://cloud.synthetic.invalid"

    let apiVersion: Int
    let bodySHA256: String
    let deviceID: String
    let epoch: Int64
    let expiresAt: Int64
    let feedID: String
    let method: String
    let nonce: String
    let origin: String
    let ownerID: String
    let projectID: String
    let producerID: String
    let range: String
    let route: String
    let signature: String

    private enum CodingKeys: String, CodingKey {
        case apiVersion, bodySHA256, deviceID, epoch, expiresAt, feedID, method, nonce
        case origin, ownerID, projectID, producerID, range, route, signature
    }

    var description: String { debugDescription }
    var debugDescription: String { "CloudDeviceProof(redacted)" }

    static func sign(scope: PreparationAuthorityScope, route: String, body: Data,
                     keyStore: any CloudDeviceKeyStore, now: Int64 = Int64(Date().timeIntervalSince1970),
                     byteRange: String? = nil, nonce fixedNonce: String? = nil) throws -> Self {
        guard now >= 0, now <= Int64.max - 30, scope.epoch >= 0,
              let epoch = Int64(exactly: scope.epoch), validRoute(route),
              validToken(keyStore.deviceID),
              [scope.ownerID, scope.projectID, scope.producerID, scope.feedID].allSatisfy(validToken) else {
            throw CloudSessionError.invalidDeviceProof
        }
        let normalizedRange = try canonicalRange(byteRange)
        let nonce: String
        if let fixedNonce {
            guard isCanonicalNonce(fixedNonce) else { throw CloudSessionError.invalidDeviceProof }
            nonce = fixedNonce
        } else {
            var random = SystemRandomNumberGenerator()
            let nonceBytes = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) })
            nonce = base64URL(nonceBytes)
        }
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let unsigned = Self(apiVersion: 1, bodySHA256: digest, deviceID: keyStore.deviceID,
                            epoch: epoch, expiresAt: now + 30, feedID: scope.feedID, method: "POST",
                            nonce: nonce, origin: Self.origin, ownerID: scope.ownerID,
                            projectID: scope.projectID, producerID: scope.producerID,
                            range: normalizedRange, route: route, signature: String(repeating: "A", count: 86))
        let message = unsigned.signingBytes()
        let signature: Data
        do {
            signature = try keyStore.sign(message)
        } catch {
            throw CloudSessionError.invalidDeviceProof
        }
        guard signature.count == 64 else { throw CloudSessionError.invalidDeviceProof }
        return Self(apiVersion: unsigned.apiVersion, bodySHA256: unsigned.bodySHA256,
                    deviceID: unsigned.deviceID, epoch: unsigned.epoch, expiresAt: unsigned.expiresAt,
                    feedID: unsigned.feedID, method: unsigned.method, nonce: unsigned.nonce,
                    origin: unsigned.origin, ownerID: unsigned.ownerID, projectID: unsigned.projectID,
                    producerID: unsigned.producerID, range: unsigned.range, route: unsigned.route,
                    signature: base64URL(signature))
    }

    func headerValue() throws -> String {
        let bytes = try CloudWireEncoding.encode(self)
        let encoded = Self.base64URL(bytes)
        guard encoded.utf8.count <= 8192 else { throw CloudSessionError.invalidDeviceProof }
        return encoded
    }

    func signingBytes() -> Data {
        let values = ["wilted-device-proof-v1", method, origin, route, bodySHA256, range,
                      String(apiVersion), deviceID, ownerID, projectID, producerID, feedID,
                      String(epoch), nonce, String(expiresAt)]
        return Data(values.joined(separator: "\n").utf8)
    }

    static func canonicalRange(_ value: String?) throws -> String {
        guard let value else { return "-" }
        guard value.utf8.count <= 64, value.hasPrefix("bytes=") else {
            throw CloudSessionError.invalidDeviceProof
        }
        let endpoints = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard endpoints.count == 2,
              let start = parseEndpoint(endpoints[0]), let end = parseEndpoint(endpoints[1]),
              end >= start, end - start < 1_048_576 else {
            throw CloudSessionError.invalidDeviceProof
        }
        return "bytes=\(start)-\(end)"
    }

    private static func parseEndpoint(_ value: Substring) -> Int64? {
        guard !value.isEmpty, value.utf8.count <= 19,
              value.utf8.allSatisfy({ (48...57).contains($0) }),
              value == "0" || value.first != "0" else { return nil }
        return Int64(value)
    }

    private static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && value.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                || [46, 58, 95, 45].contains(byte)
        }
    }

    private static func isCanonicalNonce(_ value: String) -> Bool {
        guard value.utf8.count == 43,
              value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return false }
        let padded = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="
        guard let decoded = Data(base64Encoded: padded) else { return false }
        return decoded.count == 32 && base64URL(decoded) == value
    }

    static func validRoute(_ route: String) -> Bool {
        ["/v1/preparation/status", "/v1/preparation/begin-opt-in",
         "/v1/preparation/activate-opt-in", "/v1/preparation/begin-return",
         "/v1/preparation/finish-return", "/v1/devices/enroll", "/v1/devices/revoke",
         "/v1/catalog", "/v1/media", "/v1/intents", "/v1/receipts"].contains(route)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
