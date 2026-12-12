import CryptoKit
import Foundation
import Security

/// Supplies a device identifier and Ed25519 signing operation to CloudSession.
public protocol CloudDeviceKeyStore: Sendable {
    var deviceID: String { get }
    func publicKey() throws -> Data
    func sign(_ message: Data) throws -> Data
}

/// Supplies one owner-issued identity token from protected local storage.
public protocol CloudIdentityTokenStore: Sendable {
    func loadIdentityToken() throws -> String?
    /// Optional synthetic or host-provided refresh; no account flow runs by default.
    func refreshIdentityToken() async throws -> String?
}

public extension CloudIdentityTokenStore {
    func refreshIdentityToken() async throws -> String? { nil }
}

/// Keychain operations return categories only and never include item values.
public enum CloudKeyStoreError: Error, Equatable, Sendable {
    case missingKey
    case invalidKey
    case invalidIdentityToken
    case keychainFailure
    case itemAlreadyExists
}

/// This keychain-backed Ed25519 key is touched only when an explicit cloud action signs.
public struct KeychainCloudDeviceKeyStore: CloudDeviceKeyStore {
    public let deviceID: String
    private static let service = "com.zerodelta.wilted.cloud.device-signing"
    private let account: String

    public init(deviceID: String) throws {
        guard Self.isDeviceID(deviceID) else { throw CloudKeyStoreError.invalidKey }
        self.deviceID = deviceID
        self.account = "device-\(deviceID)"
    }

    /// Creates a fresh private key in Keychain and returns only its public half.
    public func createAndStoreKey() throws -> Data {
        let key = Curve25519.Signing.PrivateKey()
        var query = itemQuery(returnData: false)
        query[kSecValueData as String] = key.rawRepresentation
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem { throw CloudKeyStoreError.itemAlreadyExists }
        guard status == errSecSuccess else { throw CloudKeyStoreError.keychainFailure }
        return key.publicKey.rawRepresentation
    }

    public func publicKey() throws -> Data {
        try privateKey().publicKey.rawRepresentation
    }

    public func sign(_ message: Data) throws -> Data {
        try privateKey().signature(for: message)
    }

    private func privateKey() throws -> Curve25519.Signing.PrivateKey {
        guard let data = try keyData() else { throw CloudKeyStoreError.missingKey }
        do {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
        } catch {
            throw CloudKeyStoreError.invalidKey
        }
    }

    private func keyData() throws -> Data? {
        var query = itemQuery(returnData: true)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw CloudKeyStoreError.keychainFailure
        }
        return data
    }

    private func itemQuery(returnData: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        if returnData { query[kSecReturnData as String] = true }
        return query
    }

    private static func isDeviceID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                || byte == 46 || byte == 45 || byte == 95 || byte == 58
        }
    }
}

/// Keychain token storage has no read at construction or in Local mode.
public struct KeychainCloudIdentityTokenStore: CloudIdentityTokenStore {
    private static let service = "com.zerodelta.wilted.cloud.synthetic.identity-token"
    private static let account = "issuer-v1"

    public init() {}

    public func loadIdentityToken() throws -> String? {
        var query = itemQuery(returnData: true)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8), Self.isToken(token) else {
            throw CloudKeyStoreError.keychainFailure
        }
        return token
    }

    /// Saves an externally issued token without returning or logging its value.
    public func storeIdentityToken(_ token: String) throws {
        guard Self.isToken(token), let data = token.data(using: .utf8) else {
            throw CloudKeyStoreError.invalidIdentityToken
        }
        let query = itemQuery(returnData: false)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insertion = query
            insertion[kSecValueData as String] = data
            insertion[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let inserted = SecItemAdd(insertion as CFDictionary, nil)
            guard inserted == errSecSuccess else { throw CloudKeyStoreError.keychainFailure }
        } else if status != errSecSuccess {
            throw CloudKeyStoreError.keychainFailure
        }
    }

    public func removeIdentityToken() throws {
        let status = SecItemDelete(itemQuery(returnData: false) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CloudKeyStoreError.keychainFailure
        }
    }

    private func itemQuery(returnData: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: false,
        ]
        if returnData { query[kSecReturnData as String] = true }
        return query
    }

    private static func isToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 8192
            && token.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && ((65...90).contains(scalar.value) || (97...122).contains(scalar.value)
                    || (48...57).contains(scalar.value) || [46, 45, 95].contains(scalar.value))
            }
    }
}
