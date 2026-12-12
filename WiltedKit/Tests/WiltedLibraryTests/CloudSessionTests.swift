import CryptoKit
import Foundation
import XCTest
@testable import WiltedLibrary

final class CloudSessionTests: XCTestCase {
    func testLocalModeDoesNotReadIdentityOrKeyOrCallTransport() async throws {
        let scope = try makeScope()
        let request = try PreparationAuthorityRequest(operation: .status, scope: scope)
        let keys = SessionTestKeyStore(deviceID: "mac-fixture-owner")
        let tokens = SessionTestTokenStore("v1.synthetic.synthetic")
        let transport = SessionTestTransport(.init(status: 200, body: Data()))
        let session = CloudSession(mode: .local, keyStore: keys, identityTokenStore: tokens, transport: transport)

        do {
            _ = try await session.send(request)
            XCTFail("Local mode must reject cloud transport")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .disabledInLocalMode)
        }
        do {
            _ = try await session.exchange(scope: scope, route: "/v1/preparation/status", body: Data("{}".utf8))
            XCTFail("Local mode must reject its internal adapter boundary")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .disabledInLocalMode)
        }
        XCTAssertEqual(tokens.readCount, 0)
        XCTAssertEqual(keys.signCount, 0)
        XCTAssertEqual(transport.sendCount, 0)
    }

    func testSyntheticSessionSignsProductionWireBodyAndRedactsDiagnostics() async throws {
        let scope = try makeScope()
        let request = try PreparationAuthorityRequest(operation: .status, scope: scope)
        let state = try PreparationAuthorityState(scope: scope, phase: .local)
        let reply = try PreparationAuthorityReply(accepted: true, state: state)
        let response = CloudHTTPResponse(status: 200, body: try CloudWireEncoding.encode(reply))
        let keys = SessionTestKeyStore(deviceID: "mac-fixture-owner")
        let token = "v1.synthetic.synthetic"
        let tokens = SessionTestTokenStore(token)
        let transport = SessionTestTransport(response)
        let session = CloudSession(mode: .synthetic, keyStore: keys, identityTokenStore: tokens, transport: transport)

        let received = try await session.send(request)
        XCTAssertTrue(received.accepted)
        let captured = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(captured.method, "POST")
        XCTAssertEqual(captured.origin, "https://cloud.synthetic.invalid")
        XCTAssertEqual(captured.path, "/v1/preparation/status")
        XCTAssertEqual(captured.body, try request.wireData())
        XCTAssertEqual(Set(captured.headers.map(\.name)),
                       ["authorization", "content-type", "x-wilted-device-id", "x-wilted-proof"])
        XCTAssertEqual(keys.signCount, 1)
        XCTAssertEqual(tokens.readCount, 1)
        let diagnostics = captured.debugDescription + String(reflecting: captured.headers)
        XCTAssertFalse(diagnostics.contains(token))
        XCTAssertFalse(diagnostics.contains("Bearer"))
        XCTAssertTrue(diagnostics.contains("redacted"))
    }

    func testWorkerMutationRoutesAreRejectedBeforeCredentialReads() async throws {
        let scope = try makeScope()
        let request = try PreparationAuthorityRequest(operation: .claim, scope: scope,
                                                       claimID: "claim-one", episodeID: "episode-one",
                                                       intentID: "intent-one")
        let keys = SessionTestKeyStore(deviceID: "mac-fixture-owner")
        let tokens = SessionTestTokenStore("v1.synthetic.synthetic")
        let transport = SessionTestTransport(.init(status: 200, body: Data()))
        let session = CloudSession(mode: .synthetic, keyStore: keys, identityTokenStore: tokens, transport: transport)

        do {
            _ = try await session.send(request)
            XCTFail("Worker mutations are outside this client interface")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedOperation)
        }
        do {
            _ = try await session.exchange(scope: scope, route: "/v1/worker/publish", body: Data("{}".utf8))
            XCTFail("Unlisted routes must be rejected before credential reads")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedOperation)
        }
        XCTAssertEqual(tokens.readCount, 0)
        XCTAssertEqual(keys.signCount, 0)
        XCTAssertEqual(transport.sendCount, 0)
    }

    func testOversizedSignedBodyIsRejectedBeforeCredentialReads() async throws {
        let scope = try makeScope()
        let keys = SessionTestKeyStore(deviceID: "mac-fixture-owner")
        let tokens = SessionTestTokenStore("v1.synthetic.synthetic")
        let transport = SessionTestTransport(.init(status: 200, body: Data()))
        let session = CloudSession(mode: .synthetic, keyStore: keys, identityTokenStore: tokens, transport: transport)

        do {
            _ = try await session.exchange(scope: scope, route: "/v1/preparation/begin-opt-in",
                                           body: Data(repeating: 0x61, count: 2_000_001))
            XCTFail("Oversized signed body must be rejected")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedOperation)
        }
        XCTAssertEqual(tokens.readCount, 0)
        XCTAssertEqual(keys.signCount, 0)
        XCTAssertEqual(transport.sendCount, 0)
    }

    func testNonSuccessStatusDoesNotExposeResponseBody() async throws {
        let scope = try makeScope()
        let request = try PreparationAuthorityRequest(operation: .status, scope: scope)
        let keys = SessionTestKeyStore(deviceID: "mac-fixture-owner")
        let tokens = SessionTestTokenStore("v1.synthetic.synthetic")
        let transport = SessionTestTransport(.init(status: 401, body: Data("credential-detail".utf8)))
        let session = CloudSession(mode: .synthetic, keyStore: keys, identityTokenStore: tokens, transport: transport)

        do {
            _ = try await session.send(request)
            XCTFail("Unauthorized responses must fail")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .rejectedStatus(401))
            XCTAssertFalse(String(describing: error).contains("credential-detail"))
        }
    }

    func testStatusRejectsEveryUnrelatedScopeAndUnexpectedPayload() async throws {
        let scope = try makeScope()
        let request = try PreparationAuthorityRequest(operation: .status, scope: scope)
        let unrelatedScopes = try [
            PreparationAuthorityScope(ownerID: "other-owner", projectID: scope.projectID,
                                      producerID: scope.producerID, feedID: scope.feedID, epoch: scope.epoch),
            PreparationAuthorityScope(ownerID: scope.ownerID, projectID: "other-project",
                                      producerID: scope.producerID, feedID: scope.feedID, epoch: scope.epoch),
            PreparationAuthorityScope(ownerID: scope.ownerID, projectID: scope.projectID,
                                      producerID: "other-producer", feedID: scope.feedID, epoch: scope.epoch),
            PreparationAuthorityScope(ownerID: scope.ownerID, projectID: scope.projectID,
                                      producerID: scope.producerID, feedID: "other-feed", epoch: scope.epoch),
            PreparationAuthorityScope(ownerID: scope.ownerID, projectID: scope.projectID,
                                      producerID: scope.producerID, feedID: scope.feedID, epoch: scope.epoch + 1),
        ]
        for other in unrelatedScopes {
            let state = try PreparationAuthorityState(scope: other, phase: .local)
            let reply = try PreparationAuthorityReply(accepted: true, state: state)
            try await assertInvalidResponse(reply, for: request)
        }
        let correctState = try PreparationAuthorityState(scope: scope, phase: .local)
        let tokenReply = try PreparationAuthorityReply(accepted: true, state: correctState, claimToken: "claim-synthetic")
        try await assertInvalidResponse(tokenReply, for: request)
        let snapshot = try makeEmptySnapshot(scope: scope)
        let snapshotReply = try PreparationAuthorityReply(accepted: true, state: correctState, snapshot: snapshot)
        try await assertInvalidResponse(snapshotReply, for: request)
    }

    private func assertInvalidResponse(_ reply: PreparationAuthorityReply,
                                       for request: PreparationAuthorityRequest) async throws {
        let response = CloudHTTPResponse(status: 200, body: try CloudWireEncoding.encode(reply))
        let session = CloudSession(mode: .synthetic,
                                   keyStore: SessionTestKeyStore(deviceID: "mac-fixture-owner"),
                                   identityTokenStore: SessionTestTokenStore("v1.synthetic.synthetic"),
                                   transport: SessionTestTransport(response))
        do {
            _ = try await session.send(request)
            XCTFail("Unrelated server reply must be rejected")
        } catch let error as CloudSessionError {
            XCTAssertEqual(error, .invalidResponse)
        }
    }

    private func makeEmptySnapshot(scope: PreparationAuthorityScope) throws -> PreparationAuthoritySnapshot {
        let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
        let policy = try PreparationAuthorityPolicy(autoKeep: false, autoDownload: false, autoPrepare: false,
                                                    keptLimit: nil, removeAds: false, timezone: "UTC",
                                                    offPeakStartMinute: nil, offPeakEndMinute: nil)
        return try PreparationAuthoritySnapshot(scope: scope, records: [
            .cursor(cursor), .policy(policy),
        ])
    }

    private func makeScope() throws -> PreparationAuthorityScope {
        try PreparationAuthorityScope(ownerID: "owner-fixture", projectID: "project-fixture",
                                      producerID: "mac-fixture-a", feedID: "feed-fixture-a", epoch: 0)
    }
}

private final class SessionTestKeyStore: CloudDeviceKeyStore, @unchecked Sendable {
    let deviceID: String
    private let privateKey = Curve25519.Signing.PrivateKey()
    private let lock = NSLock()
    private var signatures = 0

    init(deviceID: String) { self.deviceID = deviceID }
    var signCount: Int { lock.withLock { signatures } }
    func publicKey() throws -> Data { privateKey.publicKey.rawRepresentation }
    func sign(_ message: Data) throws -> Data {
        lock.withLock { signatures += 1 }
        return try privateKey.signature(for: message)
    }
}

private final class SessionTestTokenStore: CloudIdentityTokenStore, @unchecked Sendable {
    private let token: String
    private let lock = NSLock()
    private var reads = 0

    init(_ token: String) { self.token = token }
    var readCount: Int { lock.withLock { reads } }
    func loadIdentityToken() throws -> String? {
        lock.withLock { reads += 1 }
        return token
    }
}

private final class SessionTestTransport: CloudRequestTransport, @unchecked Sendable {
    private let response: CloudHTTPResponse
    private let lock = NSLock()
    private var requests: [CloudHTTPRequest] = []

    init(_ response: CloudHTTPResponse) { self.response = response }
    var sendCount: Int { lock.withLock { requests.count } }
    var lastRequest: CloudHTTPRequest? { lock.withLock { requests.last } }
    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        lock.withLock { requests.append(request) }
        return response
    }
}
