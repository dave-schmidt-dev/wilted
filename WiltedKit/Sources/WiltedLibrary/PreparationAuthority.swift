import Foundation

/// The complete identity required to admit or publish podcast work.
public struct PreparationAuthorityScope: Codable, Equatable, Hashable, Sendable {
    public let ownerID: String
    public let projectID: String
    public let producerID: String
    public let feedID: String
    public let epoch: Int
    public let protocolVersion: Int

    public init(ownerID: String, projectID: String, producerID: String, feedID: String,
                epoch: Int, protocolVersion: Int = Self.currentProtocolVersion) throws {
        guard [ownerID, projectID, producerID, feedID].allSatisfy(Self.isCloudAuthorityIdentifier),
              epoch >= 0, protocolVersion == Self.currentProtocolVersion else {
            throw PreparationAuthorityError.invalidScope
        }
        self.ownerID = ownerID
        self.projectID = projectID
        self.producerID = producerID
        self.feedID = feedID
        self.epoch = epoch
        self.protocolVersion = protocolVersion
    }

    public static let currentProtocolVersion = 1

    /// Matches the ASCII identity alphabet accepted by the Cloud device proof.
    static func isCloudAuthorityIdentifier(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty, bytes.count <= 512 else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122) || byte == 46 || byte == 95 || byte == 58 || byte == 45
        }
    }

    public func advancingEpoch() throws -> Self {
        guard epoch < Int.max else { throw PreparationAuthorityError.staleEpoch }
        return try Self(ownerID: ownerID, projectID: projectID, producerID: producerID,
                        feedID: feedID, epoch: epoch + 1, protocolVersion: protocolVersion)
    }

    fileprivate static func isForbiddenControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    private enum CodingKeys: String, CodingKey { case ownerID, projectID, producerID, feedID, epoch, protocolVersion }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(ownerID: values.decode(String.self, forKey: .ownerID),
                          projectID: values.decode(String.self, forKey: .projectID),
                          producerID: values.decode(String.self, forKey: .producerID),
                          feedID: values.decode(String.self, forKey: .feedID),
                          epoch: values.decode(Int.self, forKey: .epoch),
                          protocolVersion: values.decode(Int.self, forKey: .protocolVersion))
        } catch let error as PreparationAuthorityError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: String(describing: error)))
        }
    }
}

/// Server phases that control whether Local work may be admitted or published.
public enum PreparationAuthorityPhase: String, Codable, Equatable, Sendable {
    case local
    case frozenToCloud
    case activeCloud
    case frozenToLocal
}

/// A durable server view. The producer and epoch are checked on each operation.
public struct PreparationAuthorityState: Codable, Equatable, Sendable {
    public let scope: PreparationAuthorityScope
    public let phase: PreparationAuthorityPhase
    public let transferID: String?
    public let journalID: String?
    public let journalGeneration: Int64?
    public let snapshotDigest: String?
    public let snapshotCount: Int?

    public init(scope: PreparationAuthorityScope, phase: PreparationAuthorityPhase,
                transferID: String? = nil, journalID: String? = nil, journalGeneration: Int64? = nil,
                snapshotDigest: String? = nil, snapshotCount: Int? = nil) throws {
        let hasNoTransferProof = transferID == nil && snapshotDigest == nil && snapshotCount == nil
        let hasJournalHighWater = journalID.map(Self.isToken) == true && journalGeneration.map { $0 > 0 } == true
        let hasNoJournalHighWater = journalID == nil && (journalGeneration == nil || journalGeneration == 0)
        let valid = phase == .local
            ? hasNoTransferProof && (hasJournalHighWater || hasNoJournalHighWater)
            : transferID.map(Self.isToken) == true && hasJournalHighWater
                && snapshotDigest.map(Self.isDigest) == true && snapshotCount.map { $0 >= 0 } == true
        guard valid else {
            throw PreparationAuthorityError.invalidSnapshot
        }
        self.scope = scope
        self.phase = phase
        self.transferID = transferID
        self.journalID = journalID
        self.journalGeneration = journalGeneration
        self.snapshotDigest = snapshotDigest
        self.snapshotCount = snapshotCount
    }

    private enum CodingKeys: String, CodingKey { case scope, phase, transferID, journalID, journalGeneration, snapshotDigest, snapshotCount }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(scope: values.decode(PreparationAuthorityScope.self, forKey: .scope),
                          phase: values.decode(PreparationAuthorityPhase.self, forKey: .phase),
                          transferID: values.decodeIfPresent(String.self, forKey: .transferID),
                          journalID: values.decodeIfPresent(String.self, forKey: .journalID),
                          journalGeneration: values.decodeIfPresent(Int64.self, forKey: .journalGeneration),
                          snapshotDigest: values.decodeIfPresent(String.self, forKey: .snapshotDigest),
                          snapshotCount: values.decodeIfPresent(Int.self, forKey: .snapshotCount))
        } catch let error as PreparationAuthorityError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: String(describing: error)))
        }
    }

    private static func isToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128
            && !value.unicodeScalars.contains(where: PreparationAuthorityScope.isForbiddenControl)
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 71 && value.hasPrefix("sha256:")
            && value.dropFirst(7).allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// Local is the default only when no transfer journal exists.
    public var allowsLocalAdmission: Bool { phase == .local }
    public var allowsCloudPublication: Bool { phase == .activeCloud }
}

public enum PreparationAuthorityError: Error, Equatable, Sendable {
    case invalidScope
    case unsupportedProtocolVersion
    case invalidSnapshot
    case snapshotMismatch
    case wrongScope
    case staleEpoch
    case competingProducer
    case localWorkFrozen
    case activeAuthorityUnavailable
    case activeStoreCannotUseSyntheticTransfer
    case damagedJournal
    case staleJournal
    case transferConflict
    case serverRejected(String)
}
