import Foundation
import OSLog

private let lossyMapLog = Logger(subsystem: "com.zerodelta.wilted", category: "LossyKeyedMap")

/// A value stored under its own key in a string-keyed map, such as a feed's setting under its feed ID.
public protocol LibraryKeyedEntry {
    /// The map key this entry must be stored under.
    var entryKey: String { get }
}

extension LibraryShowStartOffset: LibraryKeyedEntry { public var entryKey: String { feedID.rawValue } }
extension LibraryShowPlaybackSpeed: LibraryKeyedEntry { public var entryKey: String { feedID.rawValue } }

/// Any JSON value, kept verbatim so an entry this build cannot decode is written back unchanged.
public enum LibraryRawJSON: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    /// An integer above `Int64.max`, kept exact instead of rounded to a Double.
    case unsigned(UInt64)
    case number(Double)
    case string(String)
    case array([LibraryRawJSON])
    case object([String: LibraryRawJSON])

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() { self = .null }
        else if let value = try? single.decode(Bool.self) { self = .bool(value) }
        else if let value = try? single.decode(Int64.self) { self = .integer(value) }
        else if let value = try? single.decode(UInt64.self) { self = .unsigned(value) }
        else if let value = try? single.decode(Double.self) { self = .number(value) }
        else if let value = try? single.decode(String.self) { self = .string(value) }
        else if let value = try? single.decode([LibraryRawJSON].self) { self = .array(value) }
        else { self = .object(try single.decode([String: LibraryRawJSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .null: try single.encodeNil()
        case let .bool(value): try single.encode(value)
        case let .integer(value): try single.encode(value)
        case let .unsigned(value): try single.encode(value)
        case let .number(value): try single.encode(value)
        case let .string(value): try single.encode(value)
        case let .array(value): try single.encode(value)
        case let .object(value): try single.encode(value)
        }
    }
}

/// A string-keyed JSON object that decodes entry by entry: one undecodable or mis-keyed value is
/// dropped from `values` and logged (key only), so it never fails its neighbours. The dropped value
/// stays in `rawEntries` and is encoded back unchanged, so a writer that round-trips the map never
/// deletes an entry it merely could not read. The wire shape is a plain JSON object.
public struct LibraryLossyKeyedMap<Value: Codable & LibraryKeyedEntry>: Codable {
    public var values: [String: Value]
    public var rawEntries: [String: LibraryRawJSON]

    public init(values: [String: Value] = [:], rawEntries: [String: LibraryRawJSON] = [:]) {
        self.values = values
        self.rawEntries = rawEntries
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        var values: [String: Value] = [:]
        var rawEntries: [String: LibraryRawJSON] = [:]
        for key in container.allKeys {
            if let value = try? container.decode(Value.self, forKey: key), value.entryKey == key.stringValue {
                values[key.stringValue] = value
            } else {
                lossyMapLog.error("Dropped an undecodable \(String(describing: Value.self), privacy: .public) entry for key \(key.stringValue).")
                rawEntries[key.stringValue] = try container.decode(LibraryRawJSON.self, forKey: key)
            }
        }
        self.init(values: values, rawEntries: rawEntries)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for (key, value) in values { try container.encode(value, forKey: Key(stringValue: key)) }
        for (key, raw) in rawEntries where values[key] == nil { try container.encode(raw, forKey: Key(stringValue: key)) }
    }
}

extension LibraryLossyKeyedMap: Equatable where Value: Equatable {}
extension LibraryLossyKeyedMap: Sendable where Value: Sendable {}
