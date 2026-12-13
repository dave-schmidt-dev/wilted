import CryptoKit
import Foundation

/// Fingerprint-only episode state. Excluded rows retain only eligibility; the
/// snapshot contains no completion/removal reason, title, listening history,
/// transcript, audio URL, or preparation history.
public struct PreparationAuthorityEpisode: Codable, Equatable, Sendable {
    public enum Eligibility: String, Codable, Sendable { case eligible, excluded }
    public enum Decision: String, Codable, Sendable { case undecided, keep, skip }
    public enum DuplicateState: String, Codable, Sendable { case none, held, same, different }

    public let episodeID: String
    public let fingerprint: String
    public let publishedAtMilliseconds: Int64?
    public let durationMilliseconds: Int64?
    public let byteCount: Int64?
    public let eligibility: Eligibility
    public let decision: Decision
    public let duplicateState: DuplicateState
    public let duplicateMembers: [String]
    public let preparedRevisionID: String?

    public init(episodeID: String, fingerprint: String, publishedAtMilliseconds: Int64?,
                durationMilliseconds: Int64?, byteCount: Int64?, eligibility: Eligibility,
                decision: Decision, duplicateState: DuplicateState, duplicateMembers: [String],
                preparedRevisionID: String? = nil) throws {
        let members = duplicateMembers.sorted()
        guard Self.isIdentity(episodeID), Self.isDigest(fingerprint),
              Self.nonnegative(publishedAtMilliseconds), Self.nonnegative(durationMilliseconds),
              Self.nonnegative(byteCount),
              (duplicateState == .none ? members.isEmpty : members.count >= 2 && members.contains(episodeID)),
              Set(members).count == members.count, members.allSatisfy(Self.isIdentity),
              (preparedRevisionID.map(Self.isRevision) ?? true) else {
            throw PreparationAuthorityError.invalidSnapshot
        }
        self.episodeID = episodeID; self.fingerprint = fingerprint
        self.publishedAtMilliseconds = publishedAtMilliseconds
        self.durationMilliseconds = durationMilliseconds; self.byteCount = byteCount
        self.eligibility = eligibility; self.decision = decision
        self.duplicateState = duplicateState; self.duplicateMembers = members
        self.preparedRevisionID = preparedRevisionID
    }

    private enum CodingKeys: String, CodingKey {
        case episodeID, fingerprint, publishedAtMilliseconds, durationMilliseconds, byteCount
        case eligibility, decision, duplicateState, duplicateMembers, preparedRevisionID
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(episodeID: values.decode(String.self, forKey: .episodeID),
                          fingerprint: values.decode(String.self, forKey: .fingerprint),
                          publishedAtMilliseconds: values.decodeIfPresent(Int64.self, forKey: .publishedAtMilliseconds),
                          durationMilliseconds: values.decodeIfPresent(Int64.self, forKey: .durationMilliseconds),
                          byteCount: values.decodeIfPresent(Int64.self, forKey: .byteCount),
                          eligibility: values.decode(Eligibility.self, forKey: .eligibility),
                          decision: values.decode(Decision.self, forKey: .decision),
                          duplicateState: values.decode(DuplicateState.self, forKey: .duplicateState),
                          duplicateMembers: values.decode([String].self, forKey: .duplicateMembers),
                          preparedRevisionID: values.decodeIfPresent(String.self, forKey: .preparedRevisionID))
        } catch let error as PreparationAuthorityError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: String(describing: error)))
        }
    }

    static func isIdentity(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && value.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
    }

    static func isDigest(_ value: String) -> Bool {
        value.count == 71 && value.hasPrefix("sha256:")
            && value.dropFirst(7).allSatisfy { "0123456789abcdef".contains($0) }
    }

    private static func isRevision(_ value: String) -> Bool {
        let bytes = value.utf8
        guard bytes.count >= 5, bytes.count <= 128, value.hasPrefix("rev-") else { return false }
        return bytes.dropFirst(4).allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122) || byte == 46 || byte == 95 || byte == 58 || byte == 45
        }
    }

    private static func nonnegative(_ value: Int64?) -> Bool { value.map { $0 >= 0 } ?? true }
}

/// Only an incremental cursor digest crosses the boundary; it cannot authorize
/// historic backfill or expose a raw feed URL or private cursor token.
public struct PreparationAuthorityCursor: Codable, Equatable, Sendable {
    public enum Admission: String, Codable, Sendable { case incremental }
    public let sequence: Int64
    public let tokenDigest: String?
    public let admission: Admission

    public init(sequence: Int64, tokenDigest: String?, admission: Admission = .incremental) throws {
        guard sequence >= 0, (tokenDigest.map(PreparationAuthorityEpisode.isDigest) ?? true) else {
            throw PreparationAuthorityError.invalidSnapshot
        }
        self.sequence = sequence; self.tokenDigest = tokenDigest; self.admission = admission
    }

    private enum CodingKeys: String, CodingKey { case sequence, tokenDigest, admission }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(sequence: values.decode(Int64.self, forKey: .sequence),
                          tokenDigest: values.decodeIfPresent(String.self, forKey: .tokenDigest),
                          admission: values.decode(Admission.self, forKey: .admission))
        } catch let error as PreparationAuthorityError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: String(describing: error)))
        }
    }
}

/// Bounded settings needed to preserve future admission behavior for one feed.
public struct PreparationAuthorityPolicy: Codable, Equatable, Sendable {
    public let autoKeep: Bool
    public let autoDownload: Bool
    public let autoPrepare: Bool
    public let keptLimit: Int?
    public let removeAds: Bool
    public let timezone: String
    public let offPeakStartMinute: Int?
    public let offPeakEndMinute: Int?
    public let adFree: Bool?
    public let removeSelfPromotion: Bool?
    public let cloudLabellingApproved: Bool?
    public let cloudLabelProvider: String?

    public init(autoKeep: Bool, autoDownload: Bool, autoPrepare: Bool, keptLimit: Int?, removeAds: Bool,
                timezone: String, offPeakStartMinute: Int?, offPeakEndMinute: Int?,
                adFree: Bool? = nil, removeSelfPromotion: Bool? = nil,
                cloudLabellingApproved: Bool? = nil, cloudLabelProvider: String? = nil) throws {
        guard (keptLimit.map { (1...100_000).contains($0) } ?? true),
              timezone.utf8.count <= 128, !timezone.isEmpty,
              !timezone.unicodeScalars.contains(where: Self.isControl),
              [offPeakStartMinute, offPeakEndMinute].allSatisfy({ $0.map { (0..<1_440).contains($0) } ?? true }),
              (offPeakStartMinute == nil) == (offPeakEndMinute == nil),
              (removeSelfPromotion != true || (removeAds && adFree != true)),
              (cloudLabelProvider == nil || cloudLabelProvider == "fixture"),
              (cloudLabelProvider == nil || cloudLabellingApproved == true),
              (cloudLabellingApproved != true || (removeAds && adFree == false
                                                   && cloudLabelProvider == "fixture")) else {
            throw PreparationAuthorityError.invalidSnapshot
        }
        self.autoKeep = autoKeep; self.autoDownload = autoDownload; self.autoPrepare = autoPrepare
        self.keptLimit = keptLimit; self.removeAds = removeAds; self.timezone = timezone
        self.offPeakStartMinute = offPeakStartMinute; self.offPeakEndMinute = offPeakEndMinute
        self.adFree = adFree; self.removeSelfPromotion = removeSelfPromotion
        self.cloudLabellingApproved = cloudLabellingApproved; self.cloudLabelProvider = cloudLabelProvider
    }

    private enum CodingKeys: String, CodingKey {
        case autoKeep, autoDownload, autoPrepare, keptLimit, removeAds, timezone, offPeakStartMinute, offPeakEndMinute
        case adFree, removeSelfPromotion, cloudLabellingApproved, cloudLabelProvider
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(autoKeep: values.decode(Bool.self, forKey: .autoKeep),
                          autoDownload: values.decode(Bool.self, forKey: .autoDownload),
                          autoPrepare: values.decode(Bool.self, forKey: .autoPrepare),
                          keptLimit: values.decodeIfPresent(Int.self, forKey: .keptLimit),
                          removeAds: values.decode(Bool.self, forKey: .removeAds),
                          timezone: values.decode(String.self, forKey: .timezone),
                          offPeakStartMinute: values.decodeIfPresent(Int.self, forKey: .offPeakStartMinute),
                          offPeakEndMinute: values.decodeIfPresent(Int.self, forKey: .offPeakEndMinute),
                          adFree: Self.decodeOptional(Bool.self, from: values, forKey: .adFree),
                          removeSelfPromotion: Self.decodeOptional(Bool.self, from: values,
                                                                   forKey: .removeSelfPromotion),
                          cloudLabellingApproved: Self.decodeOptional(Bool.self, from: values,
                                                                      forKey: .cloudLabellingApproved),
                          cloudLabelProvider: Self.decodeOptional(String.self, from: values,
                                                                  forKey: .cloudLabelProvider))
        } catch let error as PreparationAuthorityError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: String(describing: error)))
        }
    }

    private static func decodeOptional<Value: Decodable>(
        _ type: Value.Type,
        from values: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> Value? {
        guard values.contains(key) else { return nil }
        return try values.decode(Value.self, forKey: key)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }
}

/// Closed record union; the initial handoff does not include cloud-only intents.
public struct PreparationAuthoritySnapshotRecord: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case episode, cursor, policy }
    public let id: String
    public let kind: Kind
    public let episode: PreparationAuthorityEpisode?
    public let cursor: PreparationAuthorityCursor?
    public let policy: PreparationAuthorityPolicy?

    public static func episode(_ value: PreparationAuthorityEpisode) -> Self {
        Self(id: value.episodeID, kind: .episode, episode: value, cursor: nil, policy: nil)
    }
    public static func cursor(_ value: PreparationAuthorityCursor) -> Self {
        Self(id: "feed-cursor", kind: .cursor, episode: nil, cursor: value, policy: nil)
    }
    public static func policy(_ value: PreparationAuthorityPolicy) -> Self {
        Self(id: "feed-policy", kind: .policy, episode: nil, cursor: nil, policy: value)
    }

    private init(id: String, kind: Kind, episode: PreparationAuthorityEpisode?,
                 cursor: PreparationAuthorityCursor?, policy: PreparationAuthorityPolicy?) {
        self.id = id; self.kind = kind; self.episode = episode; self.cursor = cursor; self.policy = policy
    }

    private enum CodingKeys: String, CodingKey { case id, kind, episode, cursor, policy }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let id = try values.decode(String.self, forKey: .id)
        let kind = try values.decode(Kind.self, forKey: .kind)
        let episode = try values.decodeIfPresent(PreparationAuthorityEpisode.self, forKey: .episode)
        let cursor = try values.decodeIfPresent(PreparationAuthorityCursor.self, forKey: .cursor)
        let policy = try values.decodeIfPresent(PreparationAuthorityPolicy.self, forKey: .policy)
        let valid = switch kind {
        case .episode: episode != nil && cursor == nil && policy == nil && id == episode?.episodeID
        case .cursor: episode == nil && cursor != nil && policy == nil && id == "feed-cursor"
        case .policy: episode == nil && cursor == nil && policy != nil && id == "feed-policy"
        }
        guard valid else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "malformed snapshot record")) }
        self.init(id: id, kind: kind, episode: episode, cursor: cursor, policy: policy)
    }
}

/// Exact bounded state for one feed. Count and digest include all episode
/// fingerprints, current choices, and held or resolved duplicate members.
/// Empty feeds use only the cursor and policy rows.
public struct PreparationAuthoritySnapshot: Codable, Equatable, Sendable {
    public static let maximumRecordCount = 100_000
    /// Leave room for the scoped envelope and epoch changes under the 2 MB API body limit.
    public static let maximumRecordsPayloadBytes = 1_950_000
    public let schemaVersion: Int
    public let scope: PreparationAuthorityScope
    public let complete: Bool
    public let records: [PreparationAuthoritySnapshotRecord]
    public let recordCount: Int
    public let digest: String

    private struct DigestBody: Codable {
        let schemaVersion: Int
        let scope: PreparationAuthorityScope
        let complete: Bool
        let records: [PreparationAuthoritySnapshotRecord]
        let recordCount: Int
    }

    public init(scope: PreparationAuthorityScope, complete: Bool = true,
                records: [PreparationAuthoritySnapshotRecord]) throws {
        let ordered = records.sorted { $0.id < $1.id }
        guard complete, Self.validRecords(ordered) else { throw PreparationAuthorityError.invalidSnapshot }
        guard try Self.recordsPayloadIsWithinLimit(ordered) else { throw PreparationAuthorityError.invalidSnapshot }
        let body = DigestBody(schemaVersion: 1, scope: scope, complete: true,
                              records: ordered, recordCount: ordered.count)
        self.schemaVersion = 1; self.scope = scope; self.complete = true
        self.records = ordered; self.recordCount = ordered.count
        self.digest = try Self.digest(body)
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, scope, complete, records, recordCount, digest }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try values.decode(Int.self, forKey: .schemaVersion)
        let scope = try values.decode(PreparationAuthorityScope.self, forKey: .scope)
        let complete = try values.decode(Bool.self, forKey: .complete)
        let records = try values.decode([PreparationAuthoritySnapshotRecord].self, forKey: .records)
        let count = try values.decode(Int.self, forKey: .recordCount)
        let digest = try values.decode(String.self, forKey: .digest)
        guard schema == 1, complete, count == records.count, Self.validRecords(records),
              PreparationAuthorityEpisode.isDigest(digest) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unsupported or incomplete authority snapshot"))
        }
        let recordsWithinLimit: Bool
        do { recordsWithinLimit = try Self.recordsPayloadIsWithinLimit(records) }
        catch {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "cannot encode authority snapshot records"))
        }
        guard recordsWithinLimit else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "authority snapshot records exceed payload limit"))
        }
        let body = DigestBody(schemaVersion: schema, scope: scope, complete: complete, records: records, recordCount: count)
        guard try Self.digest(body) == digest else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "authority snapshot digest mismatch"))
        }
        self.schemaVersion = schema; self.scope = scope; self.complete = complete
        self.records = records; self.recordCount = count; self.digest = digest
    }

    public func validate(expectedScope: PreparationAuthorityScope? = nil) throws {
        guard schemaVersion == 1, complete, recordCount == records.count, Self.validRecords(records),
              expectedScope.map({ $0 == scope }) ?? true else { throw PreparationAuthorityError.invalidSnapshot }
        guard try Self.recordsPayloadIsWithinLimit(records) else { throw PreparationAuthorityError.invalidSnapshot }
        let body = DigestBody(schemaVersion: schemaVersion, scope: scope, complete: complete,
                              records: records, recordCount: recordCount)
        guard try Self.digest(body) == digest else { throw PreparationAuthorityError.snapshotMismatch }
    }

    public func wireData() throws -> Data {
        try validate()
        return try Self.encoder().encode(self)
    }

    /// Rebind the exact snapshot payload to a new authority epoch. The rows
    /// remain unchanged while the digest changes with the scoped envelope.
    public func rebinding(to nextScope: PreparationAuthorityScope) throws -> Self {
        guard scope.epoch < Int.max else { throw PreparationAuthorityError.staleEpoch }
        guard nextScope.ownerID == scope.ownerID, nextScope.projectID == scope.projectID,
              nextScope.producerID == scope.producerID, nextScope.feedID == scope.feedID,
              nextScope.protocolVersion == scope.protocolVersion,
              nextScope.epoch == scope.epoch + 1 else { throw PreparationAuthorityError.wrongScope }
        return try Self(scope: nextScope, records: records)
    }

    private static func validRecords(_ records: [PreparationAuthoritySnapshotRecord]) -> Bool {
        let ids = records.map(\.id)
        let episodeRecords = records.compactMap(\.episode)
        let episodeIDs = Set(episodeRecords.map(\.episodeID))
        return records.count <= maximumRecordCount && ids.allSatisfy(PreparationAuthorityEpisode.isIdentity)
            && Set(ids).count == ids.count && records == records.sorted(by: { $0.id < $1.id })
            && records.filter({ $0.kind == .cursor }).count == 1
            && records.filter({ $0.kind == .policy }).count == 1
            && episodeRecords.allSatisfy { $0.duplicateMembers.allSatisfy(episodeIDs.contains) }
    }

    private static func encoder() -> JSONEncoder {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return value
    }

    /// Measures only the canonical records array, matching the server's body-size contract.
    private static func recordsPayloadIsWithinLimit(_ records: [PreparationAuthoritySnapshotRecord]) throws -> Bool {
        try encoder().encode(records).count <= maximumRecordsPayloadBytes
    }

    private static func digest(_ value: DigestBody) throws -> String {
        let bytes = try encoder().encode(value)
        return "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
