import Foundation

/// Operations on the authenticated authority boundary. Concrete HTTP transport
/// is intentionally deferred; this wire DTO is also used by the local test bridge.
public struct PreparationAuthorityRequest: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case status
        case beginOptIn
        case activateOptIn
        case beginReturn
        case finishReturn
        case claim
        case publish
        case abandonClaim
    }

    public let protocolVersion: Int
    public let operation: Operation
    public let scope: PreparationAuthorityScope
    public let journalID: String?
    public let journalGeneration: Int64?
    public let transferID: String?
    public let snapshot: PreparationAuthoritySnapshot?
    public let snapshotDigest: String?
    public let snapshotCount: Int?
    public let claimID: String?
    public let claimToken: String?
    public let episodeID: String?
    public let intentID: String?
    public let revisionID: String?

    public init(operation: Operation, scope: PreparationAuthorityScope, journalID: String? = nil,
                journalGeneration: Int64? = nil, transferID: String? = nil,
                snapshot: PreparationAuthoritySnapshot? = nil, snapshotDigest: String? = nil,
                snapshotCount: Int? = nil, claimID: String? = nil, claimToken: String? = nil,
                episodeID: String? = nil, intentID: String? = nil, revisionID: String? = nil) throws {
        self.protocolVersion = PreparationAuthorityScope.currentProtocolVersion
        self.operation = operation; self.scope = scope; self.journalID = journalID
        self.journalGeneration = journalGeneration; self.transferID = transferID
        self.snapshot = snapshot; self.snapshotDigest = snapshotDigest; self.snapshotCount = snapshotCount
        self.claimID = claimID; self.claimToken = claimToken; self.episodeID = episodeID
        self.intentID = intentID; self.revisionID = revisionID
        try validate()
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, operation, scope, journalID, journalGeneration, transferID, snapshot
        case snapshotDigest, snapshotCount, claimID, claimToken, episodeID, intentID, revisionID
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try values.decode(Int.self, forKey: .protocolVersion)
        operation = try values.decode(Operation.self, forKey: .operation)
        scope = try values.decode(PreparationAuthorityScope.self, forKey: .scope)
        journalID = try values.decodeIfPresent(String.self, forKey: .journalID)
        journalGeneration = try values.decodeIfPresent(Int64.self, forKey: .journalGeneration)
        transferID = try values.decodeIfPresent(String.self, forKey: .transferID)
        snapshot = try values.decodeIfPresent(PreparationAuthoritySnapshot.self, forKey: .snapshot)
        snapshotDigest = try values.decodeIfPresent(String.self, forKey: .snapshotDigest)
        snapshotCount = try values.decodeIfPresent(Int.self, forKey: .snapshotCount)
        claimID = try values.decodeIfPresent(String.self, forKey: .claimID)
        claimToken = try values.decodeIfPresent(String.self, forKey: .claimToken)
        episodeID = try values.decodeIfPresent(String.self, forKey: .episodeID)
        intentID = try values.decodeIfPresent(String.self, forKey: .intentID)
        revisionID = try values.decodeIfPresent(String.self, forKey: .revisionID)
        do { try validate() }
        catch { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid authority request")) }
    }

    public func validate() throws {
        guard protocolVersion == PreparationAuthorityScope.currentProtocolVersion else {
            throw PreparationAuthorityError.unsupportedProtocolVersion
        }
        let tokenOK: (String?) -> Bool = { value in
            guard let value else { return false }
            return PreparationAuthorityEpisode.isIdentity(value) && value.utf8.count <= 128
        }
        let presentFields: Set<String> = [
            journalID == nil ? nil : "journalID",
            journalGeneration == nil ? nil : "journalGeneration",
            transferID == nil ? nil : "transferID",
            snapshot == nil ? nil : "snapshot",
            snapshotDigest == nil ? nil : "snapshotDigest",
            snapshotCount == nil ? nil : "snapshotCount",
            claimID == nil ? nil : "claimID",
            claimToken == nil ? nil : "claimToken",
            episodeID == nil ? nil : "episodeID",
            intentID == nil ? nil : "intentID",
            revisionID == nil ? nil : "revisionID"
        ].compactMap { $0 }.reduce(into: Set<String>()) { $0.insert($1) }
        let allowedFields: Set<String> = switch operation {
        case .status: []
        case .beginOptIn, .finishReturn: ["journalID", "journalGeneration", "transferID", "snapshot"]
        case .activateOptIn: ["journalID", "journalGeneration", "transferID", "snapshotDigest", "snapshotCount"]
        case .beginReturn: ["journalID", "journalGeneration", "transferID"]
        case .claim: ["claimID", "episodeID", "intentID"]
        case .publish: ["claimID", "claimToken", "revisionID"]
        case .abandonClaim: ["claimID", "claimToken"]
        }
        guard presentFields.isSubset(of: allowedFields) else { throw PreparationAuthorityError.invalidSnapshot }
        switch operation {
        case .status:
            break
        case .beginOptIn, .finishReturn:
            guard tokenOK(transferID), tokenOK(journalID), let generation = journalGeneration, generation > 0,
                  let snapshot else { throw PreparationAuthorityError.invalidSnapshot }
            try snapshot.validate(expectedScope: scope)
        case .activateOptIn:
            guard tokenOK(transferID), tokenOK(journalID), let generation = journalGeneration, generation > 0,
                  let snapshotDigest, PreparationAuthorityEpisode.isDigest(snapshotDigest),
                  let snapshotCount, snapshotCount >= 0 else { throw PreparationAuthorityError.invalidSnapshot }
        case .beginReturn:
            guard tokenOK(transferID), tokenOK(journalID), let generation = journalGeneration, generation > 0 else {
                throw PreparationAuthorityError.invalidSnapshot
            }
        case .claim:
            guard tokenOK(claimID), tokenOK(episodeID), tokenOK(intentID) else { throw PreparationAuthorityError.invalidSnapshot }
        case .publish:
            guard tokenOK(claimID), tokenOK(claimToken), tokenOK(revisionID) else { throw PreparationAuthorityError.invalidSnapshot }
        case .abandonClaim:
            guard tokenOK(claimID), tokenOK(claimToken) else { throw PreparationAuthorityError.invalidSnapshot }
        }
    }

    public func wireData() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// A reply never changes local authority unless it is accepted and matches the
/// transfer, scope, epoch and count/digest persisted in the local journal.
public struct PreparationAuthorityReply: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let accepted: Bool
    public let state: PreparationAuthorityState
    public let snapshot: PreparationAuthoritySnapshot?
    public let claimToken: String?
    public let errorCode: String?

    public init(accepted: Bool, state: PreparationAuthorityState, snapshot: PreparationAuthoritySnapshot? = nil,
                claimToken: String? = nil, errorCode: String? = nil) throws {
        self.protocolVersion = PreparationAuthorityScope.currentProtocolVersion
        self.accepted = accepted; self.state = state; self.snapshot = snapshot
        self.claimToken = claimToken; self.errorCode = errorCode
        try validate()
    }

    private enum CodingKeys: String, CodingKey { case protocolVersion, accepted, state, snapshot, claimToken, errorCode }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try values.decode(Int.self, forKey: .protocolVersion)
        accepted = try values.decode(Bool.self, forKey: .accepted)
        state = try values.decode(PreparationAuthorityState.self, forKey: .state)
        snapshot = try values.decodeIfPresent(PreparationAuthoritySnapshot.self, forKey: .snapshot)
        claimToken = try values.decodeIfPresent(String.self, forKey: .claimToken)
        errorCode = try values.decodeIfPresent(String.self, forKey: .errorCode)
        do { try validate() }
        catch { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid authority reply")) }
    }

    public func validate() throws {
        guard protocolVersion == PreparationAuthorityScope.currentProtocolVersion else {
            throw PreparationAuthorityError.unsupportedProtocolVersion
        }
        if accepted {
            guard errorCode == nil else { throw PreparationAuthorityError.invalidSnapshot }
            if let snapshot { try snapshot.validate() }
            if let claimToken, !PreparationAuthorityEpisode.isIdentity(claimToken) || claimToken.utf8.count > 128 {
                throw PreparationAuthorityError.invalidSnapshot
            }
        } else {
            guard let errorCode, !errorCode.isEmpty, errorCode.utf8.count <= 64,
                  errorCode.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }) else {
                throw PreparationAuthorityError.invalidSnapshot
            }
        }
    }
}

/// Async transport boundary for a later authenticated Cloud Run adapter and
/// the offline SQLite wire integration test.
public protocol PreparationAuthorityTransport: Sendable {
    func send(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply
}
