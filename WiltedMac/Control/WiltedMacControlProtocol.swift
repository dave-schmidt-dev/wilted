import Foundation

/// Wire constants and strict JSON codec for the local Mac control socket (protocol v1).
enum WiltedMacControlProtocol {
    static let version = 1
    static let maxRequestBytes = 65_536
    static let readTimeout: TimeInterval = 5
    static let writeTimeout: TimeInterval = 5

    static func decodeRequest(_ data: Data) throws -> WiltedMacControlRequest {
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(WiltedMacControlRequest.self, from: data)
        } catch let error as WiltedMacControlDecodeError {
            throw error
        } catch {
            throw WiltedMacControlDecodeError("Malformed request.")
        }
    }

    static func encodeResponseLine(_ response: WiltedMacControlResponse) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = (try? encoder.encode(response))
            ?? Data("{\"code\":\"failed\",\"message\":\"Could not encode response.\",\"ok\":false,\"v\":1}".utf8)
        data.append(0x0A)
        return data
    }
}

struct WiltedMacControlDecodeError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

enum WiltedMacControlCommand: String, Codable, Sendable, Equatable {
    case list
    case follow
    case unfollow
    case rename
    case headlines
    case replace
    case refresh
}

enum WiltedMacControlErrorCode: String, Codable, Sendable, Equatable {
    case badRequest = "bad-request"
    case notFound = "not-found"
    case needsConfirm = "needs-confirm"
    case busy
    case unavailable
    case failed
}

enum WiltedMacControlFeedKind: String, Codable, Sendable, Equatable {
    case podcast
    case article
}

struct WiltedMacControlFeedRow: Codable, Sendable, Equatable {
    let id: String
    let title: String
    let url: String
    let kind: WiltedMacControlFeedKind
    let headlinesOnly: Bool
    let shown: Bool
    let episodes: Int
}

struct WiltedMacControlResponse: Codable, Sendable, Equatable {
    let v: Int
    let ok: Bool
    let code: WiltedMacControlErrorCode?
    let message: String
    let feeds: [WiltedMacControlFeedRow]?

    static func ok(_ message: String, feeds: [WiltedMacControlFeedRow]? = nil) -> Self {
        Self(v: WiltedMacControlProtocol.version, ok: true, code: nil, message: message, feeds: feeds)
    }

    static func error(_ code: WiltedMacControlErrorCode, _ message: String) -> Self {
        Self(v: WiltedMacControlProtocol.version, ok: false, code: code, message: message, feeds: nil)
    }
}

enum WiltedMacControlRequest: Equatable, Sendable {
    case list
    case follow(url: URL, headlinesOnly: Bool)
    case unfollow(feed: String, confirm: Bool)
    case rename(feed: String, name: String)
    case headlines(feed: String, on: Bool)
    case replace(feed: String, newURL: URL, confirm: Bool)
    case refresh

    var command: WiltedMacControlCommand {
        switch self {
        case .list: .list
        case .follow: .follow
        case .unfollow: .unfollow
        case .rename: .rename
        case .headlines: .headlines
        case .replace: .replace
        case .refresh: .refresh
        }
    }
}

extension WiltedMacControlRequest: Decodable {
    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        static func key(_ name: String) -> Self { Self(stringValue: name)! }
    }

    init(from decoder: Decoder) throws {
        let container: KeyedDecodingContainer<AnyKey>
        do {
            container = try decoder.container(keyedBy: AnyKey.self)
        } catch {
            throw WiltedMacControlDecodeError("Request must be a JSON object.")
        }

        let version: Int
        do {
            version = try container.decode(Int.self, forKey: .key("v"))
        } catch {
            throw WiltedMacControlDecodeError("Unsupported or missing protocol version.")
        }
        guard version == WiltedMacControlProtocol.version else {
            throw WiltedMacControlDecodeError("Unsupported protocol version.")
        }

        let commandName: String
        do {
            commandName = try container.decode(String.self, forKey: .key("command"))
        } catch {
            throw WiltedMacControlDecodeError("Missing or invalid command.")
        }
        guard let command = WiltedMacControlCommand(rawValue: commandName) else {
            throw WiltedMacControlDecodeError("Unknown command.")
        }

        let allowedKeys: Set<String>
        switch command {
        case .list, .refresh:
            allowedKeys = ["v", "command"]
        case .follow:
            allowedKeys = ["v", "command", "url", "headlinesOnly"]
        case .unfollow:
            allowedKeys = ["v", "command", "feed", "confirm"]
        case .rename:
            allowedKeys = ["v", "command", "feed", "name"]
        case .headlines:
            allowedKeys = ["v", "command", "feed", "on"]
        case .replace:
            allowedKeys = ["v", "command", "feed", "newURL", "confirm"]
        }
        let presentKeys = Set(container.allKeys.map(\.stringValue))
        guard presentKeys.isSubset(of: allowedKeys) else {
            throw WiltedMacControlDecodeError("Unknown field in request.")
        }

        switch command {
        case .list:
            self = .list
        case .refresh:
            self = .refresh
        case .follow:
            let url = try Self.decodeHTTPSURL(container, key: "url")
            let headlinesOnly = try Self.decodeOptionalBool(container, key: "headlinesOnly")
            self = .follow(url: url, headlinesOnly: headlinesOnly)
        case .unfollow:
            let feed = try Self.decodeFeedTarget(container, key: "feed")
            let confirm = try Self.decodeOptionalBool(container, key: "confirm")
            self = .unfollow(feed: feed, confirm: confirm)
        case .rename:
            let feed = try Self.decodeFeedTarget(container, key: "feed")
            let name = try Self.decodeString(container, key: "name")
            self = .rename(feed: feed, name: name)
        case .headlines:
            let feed = try Self.decodeFeedTarget(container, key: "feed")
            let on = try Self.decodeRequiredBool(container, key: "on")
            self = .headlines(feed: feed, on: on)
        case .replace:
            let feed = try Self.decodeFeedTarget(container, key: "feed")
            let newURL = try Self.decodeHTTPSURL(container, key: "newURL")
            let confirm = try Self.decodeOptionalBool(container, key: "confirm")
            self = .replace(feed: feed, newURL: newURL, confirm: confirm)
        }
    }

    private static func decodeString(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> String {
        do {
            return try container.decode(String.self, forKey: .key(key))
        } catch {
            throw WiltedMacControlDecodeError("Missing or invalid \(key).")
        }
    }

    private static func decodeFeedTarget(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> String {
        let value = try decodeString(container, key: key)
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WiltedMacControlDecodeError("Missing or empty \(key).")
        }
        return value
    }

    private static func decodeHTTPSURL(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> URL {
        let raw = try decodeString(container, key: key).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              let resolved = components.url else {
            throw WiltedMacControlDecodeError("Invalid HTTPS URL in \(key).")
        }
        return resolved
    }

    private static func decodeRequiredBool(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> Bool {
        do {
            return try container.decode(Bool.self, forKey: .key(key))
        } catch {
            throw WiltedMacControlDecodeError("Missing or invalid \(key).")
        }
    }

    private static func decodeOptionalBool(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> Bool {
        let codingKey = AnyKey.key(key)
        guard container.contains(codingKey) else { return false }
        do {
            return try container.decode(Bool.self, forKey: codingKey)
        } catch {
            throw WiltedMacControlDecodeError("Invalid \(key).")
        }
    }
}
