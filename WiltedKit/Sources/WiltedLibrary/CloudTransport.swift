import Foundation

/// Network access is supplied by the caller; Wilted has no default cloud transport.
public protocol CloudRequestTransport: Sendable {
    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse
}

/// Explicit mode prevents Local from reading credentials or calling a transport.
public enum CloudSessionMode: Equatable, Sendable {
    case local
    case synthetic
}

/// Safe, non-sensitive failure categories for the session adapter.
public enum CloudSessionError: Error, Equatable, Sendable {
    case disabledInLocalMode
    case missingIdentityToken
    case invalidIdentityToken
    case invalidDeviceProof
    case responseTooLarge
    case invalidResponse
    case rejectedStatus(Int)
    case rejectedOperation
}
