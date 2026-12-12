import CryptoKit
import Foundation
import XCTest
@testable import WiltedLibrary

final class CloudInteropTests: XCTestCase {
    func testMacEnrollmentListenerStatusRotationAndRevocationAgainstOneLinuxServer() async throws {
        let scope = try PreparationAuthorityScope(ownerID: "owner-fixture", projectID: "project-fixture",
                                                  producerID: "mac-fixture-a", feedID: "feed-fixture-a", epoch: 0)
        let issuerKey = Curve25519.Signing.PrivateKey()
        let macKey = InteropDeviceKeyStore(deviceID: "mac-fixture-owner")
        let firstPhoneKey = InteropDeviceKeyStore(deviceID: "ios-fixture-listener")
        let bridge = try CloudOfflineBridge(repositoryRoot: repositoryRoot(),
                                           issuerPublicKey: issuerKey.publicKey.rawRepresentation,
                                           macOwnerPublicKey: try macKey.publicKey())
        defer { bridge.close() }

        let macToken = try Self.issueToken(issuerKey, scope: scope, principal: "wilted-mac-app")
        let macSession = Self.session(key: macKey, token: macToken, transport: bridge)
        let status = try PreparationAuthorityRequest(operation: .status, scope: scope)
        let initial = try await macSession.send(status)
        XCTAssertEqual(initial.state.scope, scope)
        XCTAssertEqual(initial.state.phase, .local)

        try await macSession.enrollDevice(scope: scope, deviceID: firstPhoneKey.deviceID,
                                          publicKey: firstPhoneKey.publicKey(), role: .iosListener)
        let listenerToken = try Self.issueToken(issuerKey, scope: scope, principal: "wilted-ios-app")
        let listenerSession = Self.session(key: firstPhoneKey, token: listenerToken, transport: bridge)
        let listenerState = try await listenerSession.send(status)
        XCTAssertEqual(listenerState.state.scope, scope)

        let wrongPrincipalSession = Self.session(key: firstPhoneKey, token: macToken, transport: bridge)
        do {
            _ = try await wrongPrincipalSession.send(status)
            XCTFail("Owner tokens must not authorize a listener key")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedStatus(401))
        }

        let rotatedPhoneKey = InteropDeviceKeyStore(deviceID: firstPhoneKey.deviceID)
        try await macSession.enrollDevice(scope: scope, deviceID: rotatedPhoneKey.deviceID,
                                          publicKey: rotatedPhoneKey.publicKey(), role: .iosListener)
        do {
            _ = try await listenerSession.send(status)
            XCTFail("An immediately replaced listener key must be denied")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedStatus(401))
        }

        let rotatedSession = Self.session(key: rotatedPhoneKey, token: listenerToken, transport: bridge)
        let rotatedStatus = try await rotatedSession.send(status)
        XCTAssertTrue(rotatedStatus.accepted)
        try await macSession.revokeDevice(scope: scope, deviceID: rotatedPhoneKey.deviceID)
        do {
            _ = try await rotatedSession.send(status)
            XCTFail("A revoked listener key must be denied immediately")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedStatus(401))
        }
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func session(key: InteropDeviceKeyStore, token: String,
                                transport: CloudOfflineBridge) -> CloudSession {
        CloudSession(mode: .synthetic, keyStore: key,
                     identityTokenStore: InteropIdentityTokenStore(token), transport: transport)
    }

    private static func issueToken(_ key: Curve25519.Signing.PrivateKey,
                                   scope: PreparationAuthorityScope, principal: String) throws -> String {
        let claims = InteropIdentityClaims(iss: "https://issuer.synthetic.invalid", sub: scope.ownerID,
                                           projectID: scope.projectID, principal: principal,
                                           aud: "wilted-cloud-synthetic-v1",
                                           exp: Int64(Date().timeIntervalSince1970) + 600)
        let payload = try CloudWireEncoding.encode(claims)
        let segment = base64URL(payload)
        let message = Data("wilted-identity-v1.\(segment)".utf8)
        let signature = try key.signature(for: message)
        return "v1.\(segment).\(base64URL(signature))"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private struct InteropIdentityClaims: Encodable {
    let iss: String
    let sub: String
    let projectID: String
    let principal: String
    let aud: String
    let exp: Int64
}

private final class InteropDeviceKeyStore: CloudDeviceKeyStore, @unchecked Sendable {
    let deviceID: String
    private let key = Curve25519.Signing.PrivateKey()

    init(deviceID: String) { self.deviceID = deviceID }
    func publicKey() throws -> Data { key.publicKey.rawRepresentation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
}

private final class InteropIdentityTokenStore: CloudIdentityTokenStore, @unchecked Sendable {
    private let token: String
    init(_ token: String) { self.token = token }
    func loadIdentityToken() throws -> String? { token }
}
