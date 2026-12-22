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
    case status
    case episodes
    case download
    case prepare
    case prepareAgain = "prepare-again"
    case cancel
    case remove
    case play
    case pause
    case rewind
    case forward
    case next
    case previous
    case seek
    case show
    case showSet = "show-set"
    case settings
    case set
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
    let episodes: [WiltedMacControlEpisodeRow]?
    let status: WiltedMacControlStatus?
    let settings: [WiltedMacControlSettingRow]?

    static func ok(
        _ message: String,
        feeds: [WiltedMacControlFeedRow]? = nil,
        episodes: [WiltedMacControlEpisodeRow]? = nil,
        status: WiltedMacControlStatus? = nil,
        settings: [WiltedMacControlSettingRow]? = nil
    ) -> Self {
        Self(
            v: WiltedMacControlProtocol.version, ok: true, code: nil, message: message,
            feeds: feeds, episodes: episodes, status: status, settings: settings
        )
    }

    static func error(_ code: WiltedMacControlErrorCode, _ message: String) -> Self {
        Self(
            v: WiltedMacControlProtocol.version, ok: false, code: code, message: message,
            feeds: nil, episodes: nil, status: nil, settings: nil
        )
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
    case status
    case episodes(
        feed: String?,
        state: WiltedMacControlEpisodeState?,
        search: String?,
        limit: Int
    )
    case download(episode: String)
    case prepare(episode: String)
    case prepareAgain(episode: String)
    case cancel(episode: String)
    case remove(episode: String, confirm: Bool)
    case play(episode: String?)
    case pause
    case rewind
    case forward
    case next
    case previous
    case seek(seconds: Double)
    case show(feed: String)
    case showSet(feed: String, key: String, value: String, confirm: Bool)
    case settings
    case set(key: String, value: String, confirm: Bool)

    var command: WiltedMacControlCommand {
        switch self {
        case .list: .list
        case .follow: .follow
        case .unfollow: .unfollow
        case .rename: .rename
        case .headlines: .headlines
        case .replace: .replace
        case .refresh: .refresh
        case .status: .status
        case .episodes: .episodes
        case .download: .download
        case .prepare: .prepare
        case .prepareAgain: .prepareAgain
        case .cancel: .cancel
        case .remove: .remove
        case .play: .play
        case .pause: .pause
        case .rewind: .rewind
        case .forward: .forward
        case .next: .next
        case .previous: .previous
        case .seek: .seek
        case .show: .show
        case .showSet: .showSet
        case .settings: .settings
        case .set: .set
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
        case .list, .refresh, .status, .pause, .rewind, .forward, .next, .previous, .settings:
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
        case .episodes:
            allowedKeys = ["v", "command", "feed", "state", "search", "limit"]
        case .download, .prepare, .prepareAgain, .cancel:
            allowedKeys = ["v", "command", "episode"]
        case .remove:
            allowedKeys = ["v", "command", "episode", "confirm"]
        case .play:
            allowedKeys = ["v", "command", "episode"]
        case .seek:
            allowedKeys = ["v", "command", "seconds"]
        case .show:
            allowedKeys = ["v", "command", "feed"]
        case .showSet:
            allowedKeys = ["v", "command", "feed", "key", "value", "confirm"]
        case .set:
            allowedKeys = ["v", "command", "key", "value", "confirm"]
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
        case .status:
            self = .status
        case .episodes:
            let feed = try Self.decodeOptionalFeedTarget(container, key: "feed")
            let state = try Self.decodeOptionalState(container, key: "state")
            let search = try Self.decodeOptionalString(container, key: "search")
            let limit = try Self.decodeLimit(container, key: "limit")
            self = .episodes(feed: feed, state: state, search: search, limit: limit)
        case .download:
            self = .download(episode: try Self.decodeEpisodeTarget(container, key: "episode"))
        case .prepare:
            self = .prepare(episode: try Self.decodeEpisodeTarget(container, key: "episode"))
        case .prepareAgain:
            self = .prepareAgain(episode: try Self.decodeEpisodeTarget(container, key: "episode"))
        case .cancel:
            self = .cancel(episode: try Self.decodeEpisodeTarget(container, key: "episode"))
        case .remove:
            let episode = try Self.decodeEpisodeTarget(container, key: "episode")
            let confirm = try Self.decodeOptionalBool(container, key: "confirm")
            self = .remove(episode: episode, confirm: confirm)
        case .play:
            self = .play(episode: try Self.decodeOptionalEpisodeTarget(container, key: "episode"))
        case .pause:
            self = .pause
        case .rewind:
            self = .rewind
        case .forward:
            self = .forward
        case .next:
            self = .next
        case .previous:
            self = .previous
        case .seek:
            self = .seek(seconds: try Self.decodeSeconds(container, key: "seconds"))
        case .show:
            self = .show(feed: try Self.decodeFeedTarget(container, key: "feed"))
        case .showSet:
            self = .showSet(
                feed: try Self.decodeFeedTarget(container, key: "feed"),
                key: try Self.decodeFeedTarget(container, key: "key"),
                value: try Self.decodeString(container, key: "value"),
                confirm: try Self.decodeOptionalBool(container, key: "confirm")
            )
        case .settings:
            self = .settings
        case .set:
            self = .set(
                key: try Self.decodeFeedTarget(container, key: "key"),
                value: try Self.decodeString(container, key: "value"),
                confirm: try Self.decodeOptionalBool(container, key: "confirm")
            )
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

    private static func decodeEpisodeTarget(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> String {
        try decodeFeedTarget(container, key: key)
    }

    private static func decodeOptionalEpisodeTarget(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> String? {
        let codingKey = AnyKey.key(key)
        guard container.contains(codingKey) else { return nil }
        return try decodeEpisodeTarget(container, key: key)
    }

    private static func decodeOptionalFeedTarget(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> String? {
        let codingKey = AnyKey.key(key)
        guard container.contains(codingKey) else { return nil }
        return try decodeFeedTarget(container, key: key)
    }

    private static func decodeOptionalString(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> String? {
        let codingKey = AnyKey.key(key)
        guard container.contains(codingKey) else { return nil }
        do {
            return try container.decode(String.self, forKey: codingKey)
        } catch {
            throw WiltedMacControlDecodeError("Invalid \(key).")
        }
    }

    private static func decodeOptionalState(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> WiltedMacControlEpisodeState? {
        let codingKey = AnyKey.key(key)
        guard container.contains(codingKey) else { return nil }
        let raw = try decodeString(container, key: key)
        guard let state = WiltedMacControlEpisodeState(rawValue: raw) else {
            throw WiltedMacControlDecodeError("Invalid state.")
        }
        return state
    }

    private static func decodeLimit(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> Int {
        let codingKey = AnyKey.key(key)
        guard container.contains(codingKey) else { return 50 }
        let value: Int
        do {
            value = try container.decode(Int.self, forKey: codingKey)
        } catch {
            throw WiltedMacControlDecodeError("Invalid limit.")
        }
        guard (1...500).contains(value) else {
            throw WiltedMacControlDecodeError("Limit must be between 1 and 500.")
        }
        return value
    }

    private static func decodeSeconds(
        _ container: KeyedDecodingContainer<AnyKey>,
        key: String
    ) throws -> Double {
        let codingKey = AnyKey.key(key)
        let value: Double
        do {
            value = try container.decode(Double.self, forKey: codingKey)
        } catch {
            throw WiltedMacControlDecodeError("Missing or invalid seconds.")
        }
        guard value.isFinite, value >= 0 else {
            throw WiltedMacControlDecodeError("Seconds must be finite and 0 or more.")
        }
        return value
    }
}
