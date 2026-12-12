import Foundation
import WiltedDomain

/// The same signed adapter used by the authority coordinator and offline tests.
public struct CloudSession: PreparationAuthorityTransport, Sendable {
    private let mode: CloudSessionMode
    private let keyStore: any CloudDeviceKeyStore
    private let identityTokenStore: any CloudIdentityTokenStore
    private let transport: any CloudRequestTransport

    public init(mode: CloudSessionMode, keyStore: any CloudDeviceKeyStore,
                identityTokenStore: any CloudIdentityTokenStore,
                transport: any CloudRequestTransport) {
        self.mode = mode
        self.keyStore = keyStore
        self.identityTokenStore = identityTokenStore
        self.transport = transport
    }

    /// Sends only coordinator lifecycle and status requests on the synthetic API.
    public func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        guard mode == .synthetic else { throw CloudSessionError.disabledInLocalMode }
        let route = try route(for: request.operation)
        let body: Data
        do { body = try request.wireData() }
        catch { throw CloudSessionError.rejectedOperation }
        guard !body.isEmpty, body.count <= 2_000_000 else { throw CloudSessionError.rejectedOperation }
        let response = try await exchange(scope: request.scope, route: route, body: body)
        guard response.status == 200 else { throw CloudSessionError.rejectedStatus(response.status) }
        guard response.body.count <= 2_000_000 else { throw CloudSessionError.responseTooLarge }
        do {
            let reply = try JSONDecoder().decode(PreparationAuthorityReply.self, from: response.body)
            try reply.validate()
            try validate(reply: reply, request: request)
            return reply
        } catch {
            throw CloudSessionError.invalidResponse
        }
    }

    /// Enrolls a separately generated device public key with Mac-owner authority.
    public func enrollDevice(scope: PreparationAuthorityScope, deviceID: String,
                             publicKey: Data, role: CloudEnrolledDeviceRole) async throws {
        guard mode == .synthetic else { throw CloudSessionError.disabledInLocalMode }
        guard publicKey.count == 32 else { throw CloudSessionError.rejectedOperation }
        let request = CloudEnrollmentRequest(scope: scope, deviceID: deviceID,
                                             publicKey: Self.base64URL(publicKey), role: role.rawValue)
        let body: Data
        do { body = try CloudWireEncoding.encode(request) }
        catch { throw CloudSessionError.rejectedOperation }
        guard body.count <= 2_000_000 else { throw CloudSessionError.rejectedOperation }
        try await sendDeviceAction(scope: scope, route: "/v1/devices/enroll", body: body)
    }

    /// Revokes a device immediately at the authority store.
    public func revokeDevice(scope: PreparationAuthorityScope, deviceID: String) async throws {
        guard mode == .synthetic else { throw CloudSessionError.disabledInLocalMode }
        let request = CloudRevokeRequest(scope: scope, deviceID: deviceID)
        let body: Data
        do { body = try CloudWireEncoding.encode(request) }
        catch { throw CloudSessionError.rejectedOperation }
        guard body.count <= 2_000_000 else { throw CloudSessionError.rejectedOperation }
        try await sendDeviceAction(scope: scope, route: "/v1/devices/revoke", body: body)
    }

    /// Reads one typed page of the owner-scoped supplemental catalog.
    public func fetchCatalogPage(scope: PreparationAuthorityScope, afterSequence: Int64,
                                 snapshotSequence: Int64? = nil,
                                 afterEpisodeID: String? = nil) async throws -> CloudCatalogPage {
        try await CloudLibraryClient(session: self).catalogPage(
            scope: scope, afterSequence: afterSequence,
            snapshotSequence: snapshotSequence, afterEpisodeID: afterEpisodeID
        )
    }

    /// Reads one bounded signed byte range for a specific immutable revision.
    public func fetchMediaRange(scope: PreparationAuthorityScope, entryID: WiltedDomain.ItemID,
                                descriptor: CloudRevisionDescriptor, start: Int64, end: Int64,
                                allowIdentityRefresh: Bool = true) async throws -> CloudMediaRangeResponse {
        try await CloudLibraryClient(session: self).mediaRange(
            scope: scope, entryID: entryID, descriptor: descriptor,
            start: start, end: end, allowIdentityRefresh: allowIdentityRefresh
        )
    }

    /// Submits one durable listener intent for an exact item and revision.
    public func submitListenerIntent(_ intent: CloudListenerIntent,
                                     scope: PreparationAuthorityScope) async throws -> CloudIntentReceipt {
        try await CloudLibraryClient(session: self).submit(intent, using: scope)
    }

    /// Reads one bounded page of durable listener receipts.
    public func fetchReceipts(scope: PreparationAuthorityScope,
                              afterSequence: Int64) async throws -> CloudReceiptPage {
        try await CloudLibraryClient(session: self).receipts(scope: scope, afterSequence: afterSequence)
    }

    private func sendDeviceAction(scope: PreparationAuthorityScope, route: String, body: Data) async throws {
        let response = try await exchange(scope: scope, route: route, body: body)
        guard response.status == 200 else { throw CloudSessionError.rejectedStatus(response.status) }
        guard response.body.count <= 16_384 else { throw CloudSessionError.responseTooLarge }
        do {
            let reply = try JSONDecoder().decode(CloudDeviceActionReply.self, from: response.body)
            guard reply.protocolVersion == PreparationAuthorityScope.currentProtocolVersion,
                  reply.accepted else { throw CloudSessionError.rejectedOperation }
        } catch let error as CloudSessionError {
            throw error
        } catch {
            throw CloudSessionError.invalidResponse
        }
    }

    func exchange(scope: PreparationAuthorityScope, route: String, body: Data,
                  byteRange: String? = nil, allowIdentityRefresh: Bool = false) async throws -> CloudHTTPResponse {
        guard mode == .synthetic else { throw CloudSessionError.disabledInLocalMode }
        guard !body.isEmpty, body.count <= 2_000_000 else { throw CloudSessionError.rejectedOperation }
        guard CloudDeviceProof.validRoute(route) else { throw CloudSessionError.rejectedOperation }
        let token: String
        do {
            guard let stored = try identityTokenStore.loadIdentityToken(), Self.validToken(stored) else {
                throw CloudSessionError.missingIdentityToken
            }
            token = stored
        } catch let error as CloudSessionError {
            throw error
        } catch {
            throw CloudSessionError.invalidIdentityToken
        }
        let normalizedRange = try CloudDeviceProof.canonicalRange(byteRange)
        let request = try signedRequest(scope: scope, route: route, body: body,
                                        byteRange: normalizedRange, token: token)
        let response = try await transport.send(request)
        guard allowIdentityRefresh, route == "/v1/media", response.status == 401 else { return response }
        let refreshed: String?
        do { refreshed = try await identityTokenStore.refreshIdentityToken() }
        catch { throw CloudSessionError.invalidIdentityToken }
        guard let refreshed, Self.validToken(refreshed) else { return response }
        let retry = try signedRequest(scope: scope, route: route, body: body,
                                      byteRange: normalizedRange, token: refreshed)
        let retried = try await transport.send(retry)
        return CloudHTTPResponse(status: retried.status, body: retried.body,
                                 headers: retried.headers, identityRefreshUsed: true)
    }

    private func signedRequest(scope: PreparationAuthorityScope, route: String, body: Data,
                               byteRange: String, token: String) throws -> CloudHTTPRequest {
        let range = byteRange == "-" ? nil : byteRange
        let proof = try CloudDeviceProof.sign(scope: scope, route: route, body: body,
                                              keyStore: keyStore, byteRange: range)
        let proofHeader = try proof.headerValue()
        var headers = [
            CloudHeader(name: "authorization", value: "Bearer \(token)"),
            CloudHeader(name: "content-type", value: "application/json"),
            CloudHeader(name: "x-wilted-device-id", value: keyStore.deviceID),
            CloudHeader(name: "x-wilted-proof", value: proofHeader),
        ]
        if let range { headers.append(CloudHeader(name: "range", value: range)) }
        return CloudHTTPRequest(method: "POST", origin: CloudDeviceProof.origin,
                                path: route, headers: headers, body: body)
    }

    private func validate(reply: PreparationAuthorityReply, request: PreparationAuthorityRequest) throws {
        guard reply.accepted, reply.claimToken == nil, reply.errorCode == nil else {
            throw CloudSessionError.invalidResponse
        }
        let scope = request.scope
        let sameScope = reply.state.scope == scope
        let advancedScope = try? scope.advancingEpoch()
        switch request.operation {
        case .status:
            guard sameScope, reply.snapshot == nil else { throw CloudSessionError.invalidResponse }
        case .beginOptIn:
            guard reply.snapshot == nil else { throw CloudSessionError.invalidResponse }
            if reply.state.phase == .frozenToCloud {
                guard sameScope else { throw CloudSessionError.invalidResponse }
            } else if reply.state.phase == .activeCloud {
                guard let advancedScope, reply.state.scope == advancedScope else {
                    throw CloudSessionError.invalidResponse
                }
            } else {
                throw CloudSessionError.invalidResponse
            }
        case .activateOptIn:
            guard let advancedScope, reply.state.phase == .activeCloud, reply.state.scope == advancedScope,
                  reply.snapshot == nil else { throw CloudSessionError.invalidResponse }
        case .beginReturn:
            guard sameScope, reply.state.phase == .frozenToLocal,
                  let snapshot = reply.snapshot, snapshot.scope == scope,
                  reply.state.snapshotDigest == snapshot.digest,
                  reply.state.snapshotCount == snapshot.recordCount else {
                throw CloudSessionError.invalidResponse
            }
        case .finishReturn:
            guard let advancedScope, reply.state.phase == .local, reply.state.scope == advancedScope,
                  reply.snapshot == nil else { throw CloudSessionError.invalidResponse }
        case .claim, .publish, .abandonClaim:
            throw CloudSessionError.rejectedOperation
        }
    }

    private func route(for operation: PreparationAuthorityRequest.Operation) throws -> String {
        switch operation {
        case .status: "/v1/preparation/status"
        case .beginOptIn: "/v1/preparation/begin-opt-in"
        case .activateOptIn: "/v1/preparation/activate-opt-in"
        case .beginReturn: "/v1/preparation/begin-return"
        case .finishReturn: "/v1/preparation/finish-return"
        case .claim, .publish, .abandonClaim: throw CloudSessionError.rejectedOperation
        }
    }

    private static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 8192 && value.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                || [46, 45, 95].contains(byte)
        }
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

public enum CloudEnrolledDeviceRole: String, Sendable {
    case macOwner = "mac-owner"
    case iosListener = "ios-listener"
}

private struct CloudEnrollmentRequest: Encodable {
    let scope: PreparationAuthorityScope
    let deviceID: String
    let publicKey: String
    let role: String
}

private struct CloudRevokeRequest: Encodable {
    let scope: PreparationAuthorityScope
    let deviceID: String
}

private struct CloudDeviceActionReply: Decodable {
    let accepted: Bool
    let protocolVersion: Int
}
