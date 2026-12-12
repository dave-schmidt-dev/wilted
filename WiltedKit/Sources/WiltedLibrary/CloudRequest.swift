import Foundation

/// One synthetic API request carried only through an injected transport.
public struct CloudHTTPRequest: CustomDebugStringConvertible, CustomStringConvertible, Equatable, Sendable {
    public let method: String
    public let origin: String
    public let path: String
    public let headers: [CloudHeader]
    public let body: Data

    init(method: String, origin: String, path: String, headers: [CloudHeader], body: Data) {
        self.method = method
        self.origin = origin
        self.path = path
        self.headers = headers
        self.body = body
    }

    public var description: String { debugDescription }
    public var debugDescription: String {
        "CloudHTTPRequest(method: \(method), path: \(path), headerNames: \(headers.map(\.name).sorted()), bodyBytes: \(body.count), values: redacted)"
    }
}

/// A lowercase, unambiguous HTTP header used by signed requests.
public struct CloudHeader: Codable, CustomDebugStringConvertible, CustomStringConvertible, Equatable, Sendable {
    public let name: String
    public let value: String

    init(name: String, value: String) {
        self.name = name
        self.value = value
    }

    public var description: String { debugDescription }
    public var debugDescription: String { "CloudHeader(name: \(name), value: redacted)" }
}

/// The bounded response returned by a transport capability.
public struct CloudHTTPResponse: Equatable, Sendable {
    public let status: Int
    public let body: Data
    public let headers: [CloudHeader]
    let identityRefreshUsed: Bool

    public init(status: Int, body: Data, headers: [CloudHeader] = [], identityRefreshUsed: Bool = false) {
        self.status = status
        self.body = body
        self.headers = headers
        self.identityRefreshUsed = identityRefreshUsed
    }

    /// Returns one response header without depending on HTTP header casing.
    public func header(named name: String) -> String? {
        let matches = headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1 else { return nil }
        return matches[0].value
    }
}

enum CloudWireEncoding {
    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
