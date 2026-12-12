import Foundation
import WiltedDomain

/// Stable idempotency key created by the device before a listener action is hidden.
public struct CloudOperationID: Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init() { rawValue = UUID().uuidString.lowercased() }

    public init(rawValue: String) throws {
        guard UUID(uuidString: rawValue)?.uuidString.lowercased() == rawValue else {
            throw CloudSessionError.rejectedOperation
        }
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// A scoped listener action stored locally before the row can disappear from a view.
public struct CloudListenerIntent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case completed, removed, restore
    }

    public let scope: PreparationAuthorityScope
    public let operationID: CloudOperationID
    public let entryID: ItemID
    public let revisionID: RevisionID
    public let kind: Kind
    /// The authority generation the listener actually observed when acting.
    public let expectedEpoch: Int

    public init(scope: PreparationAuthorityScope, operationID: CloudOperationID = CloudOperationID(),
                entryID: ItemID, revisionID: RevisionID, kind: Kind,
                expectedEpoch: Int? = nil) throws {
        let epoch = expectedEpoch ?? scope.epoch
        guard epoch >= 0, epoch <= scope.epoch else { throw CloudSessionError.rejectedOperation }
        self.scope = scope
        self.operationID = operationID
        self.entryID = entryID
        self.revisionID = revisionID
        self.kind = kind
        self.expectedEpoch = epoch
    }

    /// Carries an offline action to a successor authority without changing its observed epoch.
    public func forwarded(to successor: PreparationAuthorityScope) throws -> Self {
        guard scope.ownerID == successor.ownerID, scope.projectID == successor.projectID,
              scope.producerID == successor.producerID, scope.feedID == successor.feedID,
              successor.epoch >= scope.epoch else { throw CloudSessionError.rejectedOperation }
        return try Self(scope: successor, operationID: operationID, entryID: entryID,
                        revisionID: revisionID, kind: kind, expectedEpoch: expectedEpoch)
    }

    private enum CodingKeys: String, CodingKey {
        case scope, operationID, episodeID, revisionID, kind, expectedEpoch
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            scope: values.decode(PreparationAuthorityScope.self, forKey: .scope),
            operationID: CloudOperationID(rawValue: values.decode(String.self, forKey: .operationID)),
            entryID: ItemID(rawValue: values.decode(String.self, forKey: .episodeID)),
            revisionID: RevisionID(rawValue: values.decode(String.self, forKey: .revisionID)),
            kind: values.decode(Kind.self, forKey: .kind),
            expectedEpoch: values.decode(Int.self, forKey: .expectedEpoch)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(scope, forKey: .scope)
        try values.encode(operationID.rawValue, forKey: .operationID)
        try values.encode(entryID.rawValue, forKey: .episodeID)
        try values.encode(revisionID.rawValue, forKey: .revisionID)
        try values.encode(kind, forKey: .kind)
        try values.encode(expectedEpoch, forKey: .expectedEpoch)
    }
}

/// The server's durable result for one operation; result codes remain forward-compatible.
public struct CloudIntentReceipt: Codable, Equatable, Sendable {
    public let operationID: CloudOperationID
    public let entryID: ItemID
    public let revisionID: RevisionID
    public let kind: CloudListenerIntent.Kind
    public let expectedEpoch: Int
    public let acceptedEpoch: Int
    public let resultCode: String
    public let serverSequence: Int64

    public var isAccepted: Bool {
        resultCode == "accepted" || resultCode == "queued"
            || resultCode == "already_completed" || resultCode == "already_visible"
    }
    public var isPending: Bool { resultCode == "queued" }

    private enum CodingKeys: String, CodingKey {
        case operationID, episodeID, revisionID, kind, expectedEpoch, acceptedEpoch, resultCode, serverSequence
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let operationID = try CloudOperationID(rawValue: values.decode(String.self, forKey: .operationID))
        let entryID = try ItemID(rawValue: values.decode(String.self, forKey: .episodeID))
        let revisionID = try RevisionID(rawValue: values.decode(String.self, forKey: .revisionID))
        let kind = try values.decode(CloudListenerIntent.Kind.self, forKey: .kind)
        let expectedEpoch = try values.decode(Int.self, forKey: .expectedEpoch)
        let acceptedEpoch = try values.decode(Int.self, forKey: .acceptedEpoch)
        let resultCode = try values.decode(String.self, forKey: .resultCode)
        let serverSequence = try values.decode(Int64.self, forKey: .serverSequence)
        guard expectedEpoch >= 0, acceptedEpoch >= 0, serverSequence >= 0,
              !resultCode.isEmpty, resultCode.utf8.count <= 128,
              resultCode.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "invalid cloud listener receipt"))
        }
        self.operationID = operationID
        self.entryID = entryID
        self.revisionID = revisionID
        self.kind = kind
        self.expectedEpoch = expectedEpoch
        self.acceptedEpoch = acceptedEpoch
        self.resultCode = resultCode
        self.serverSequence = serverSequence
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(operationID.rawValue, forKey: .operationID)
        try values.encode(entryID.rawValue, forKey: .episodeID)
        try values.encode(revisionID.rawValue, forKey: .revisionID)
        try values.encode(kind, forKey: .kind)
        try values.encode(expectedEpoch, forKey: .expectedEpoch)
        try values.encode(acceptedEpoch, forKey: .acceptedEpoch)
        try values.encode(resultCode, forKey: .resultCode)
        try values.encode(serverSequence, forKey: .serverSequence)
    }
}

struct CloudIntentReply: Decodable, Sendable {
    let protocolVersion: Int
    let accepted: Bool
    let receipt: CloudIntentReceipt
}

public struct CloudReceiptPage: Decodable, Equatable, Sendable {
    public let protocolVersion: Int
    public let highWater: Int64
    public let nextCursor: Int64
    public let complete: Bool
    public let receipts: [CloudIntentReceipt]
}
