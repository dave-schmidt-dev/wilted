import Foundation
import CryptoKit
import WiltedDomain

/// A verified cloud preparation published as the ready revision on the Mac.
///
/// The importer creates this only after validating the signed manifest, its
/// episode and revision bindings, and the received audio hash. It is stored as
/// a typed journal evidence payload so selector decisions survive relaunches.
public struct CloudPreparationProvenance: Equatable, Sendable {
    public static let evidenceKindPrefix = "cloud-preparation-import"
    public static let evidenceKind = "cloud-preparation-import-v1"

    public let episodeID: ItemID
    public let revisionID: RevisionID
    public let intentID: String
    public let policyDigest: String
    public let manifestSHA256: String

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.episodeID == rhs.episodeID
            && lhs.revisionID == rhs.revisionID
            && lhs.intentID.utf8.elementsEqual(rhs.intentID.utf8)
            && lhs.policyDigest.utf8.elementsEqual(rhs.policyDigest.utf8)
            && lhs.manifestSHA256 == rhs.manifestSHA256
    }

    public struct ImportRequestScope: Equatable, Sendable {
        public let kind: String
        public let episodeID: ItemID
        public let revisionID: String?
        public let intentDigest: String?

        fileprivate init(kind: String, episodeID: ItemID, revisionID: String?, intentDigest: String?) {
            self.kind = kind
            self.episodeID = episodeID
            self.revisionID = revisionID
            self.intentDigest = intentDigest
        }
    }

    public init(episodeID: ItemID, revisionID: RevisionID, intentID: String,
                policyDigest: String, manifestSHA256: String) throws {
        try Self.validateIntentID(intentID)
        try Self.validateOpaque(policyDigest, field: "policyDigest", maximum: 256)
        guard manifestSHA256.count == 64,
              manifestSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw DomainError.invalidValue(field: "cloud manifest digest", reason: "must be lowercase SHA-256")
        }
        self.episodeID = episodeID
        self.revisionID = revisionID
        self.intentID = intentID
        self.policyDigest = policyDigest
        self.manifestSHA256 = manifestSHA256
    }

    /// Decodes only the complete versioned evidence contract; partial or
    /// unknown evidence must remain a selector hold.
    public init(evidence: PreparationEvidence) throws {
        guard evidence.kind == Self.evidenceKind,
              Set(evidence.fields.keys) == Set([
                "episodeID", "revisionID", "intentID", "policyDigest", "manifestSHA256",
              ]),
              let episode = evidence.fields["episodeID"],
              let revision = evidence.fields["revisionID"],
              let intent = evidence.fields["intentID"],
              let policy = evidence.fields["policyDigest"],
              let manifest = evidence.fields["manifestSHA256"] else {
            throw DomainError.invalidValue(field: "cloud preparation evidence", reason: "unknown or incomplete")
        }
        try self.init(
            episodeID: ItemID(rawValue: episode), revisionID: RevisionID(rawValue: revision),
            intentID: intent, policyDigest: policy, manifestSHA256: manifest
        )
    }

    public func makeEvidence() throws -> PreparationEvidence {
        try PreparationEvidence(kind: Self.evidenceKind, fields: [
            "episodeID": episodeID.rawValue,
            "revisionID": revisionID.rawValue,
            "intentID": intentID,
            "policyDigest": policyDigest,
            "manifestSHA256": manifestSHA256,
        ])
    }

    /// The durable request identity shared by importer, journal writer, and
    /// selector. Episode and ready revision are part of the key, not payload
    /// fields that can be accidentally grouped with another row.
    public static func importRequestID(episodeID: ItemID, revisionID: RevisionID,
                                       intentID: String) throws -> String {
        try validateIntentID(intentID)
        return "\(evidenceKind)|\(episodeID.rawValue)|\(revisionID.rawValue)|\(intentDigest(intentID))"
    }

    /// Recovers enough identity from an import request prefix to hold an
    /// episode when its journal payload is missing or corrupt.
    public static func importRequestScope(_ requestID: String) -> ImportRequestScope? {
        let parts = requestID.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let kind = parts.first, kind.hasPrefix(evidenceKindPrefix), parts.count >= 2,
              let episodeID = try? ItemID(rawValue: parts[1]) else { return nil }
        let revisionID = parts.count >= 3 ? (try? RevisionID(rawValue: parts[2]))?.rawValue : nil
        let digest = parts.count == 4 && parts[3].range(
            of: "^[0-9a-f]{64}$", options: .regularExpression
        ) != nil ? parts[3] : nil
        return ImportRequestScope(kind: kind, episodeID: episodeID, revisionID: revisionID, intentDigest: digest)
    }

    fileprivate static func validateOpaque(_ value: String, field: String, maximum: Int) throws {
        guard !value.isEmpty, value.count <= maximum,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw DomainError.invalidValue(field: field, reason: "must be bounded and contain no control characters")
        }
    }

    fileprivate static func validateIntentID(_ value: String) throws {
        let autoPrefix = Array("auto:".utf8)
        if value.utf8.starts(with: autoPrefix) {
            let digest = value.utf8.dropFirst(autoPrefix.count)
            guard digest.count == 64,
                  digest.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw DomainError.invalidValue(field: "intentID", reason: "automatic intent must contain a lowercase SHA-256 digest")
            }
            return
        }
        let manualPrefixCount = "manual:".unicodeScalars.count
        if value.utf8.starts(with: Array("manual:".utf8)) {
            let operation = value.unicodeScalars.dropFirst(manualPrefixCount)
            guard !operation.isEmpty, operation.count <= 128,
                  operation.allSatisfy({ $0.value >= 0x20 }) else {
                throw DomainError.invalidValue(field: "intentID", reason: "manual intent must contain 1 to 128 non-control scalars")
            }
            return
        }
        throw DomainError.invalidValue(field: "intentID", reason: "must use the automatic or manual queue format")
    }

    public static func intentDigest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// A user-authorized request to reprocess a cloud-imported ready revision.
/// The selector accepts it only when it names that exact episode and revision.
public struct CloudPreparationIntent: Equatable, Sendable {
    public enum Reason: Equatable, Sendable { case policyChanged, reprocess }

    public let episodeID: ItemID
    public let revisionID: RevisionID
    public let intentID: String
    public let policyDigest: String
    public let reason: Reason

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.episodeID == rhs.episodeID
            && lhs.revisionID == rhs.revisionID
            && lhs.intentID.utf8.elementsEqual(rhs.intentID.utf8)
            && lhs.policyDigest.utf8.elementsEqual(rhs.policyDigest.utf8)
            && lhs.reason == rhs.reason
    }

    public init(episodeID: ItemID, revisionID: RevisionID, intentID: String,
                policyDigest: String, reason: Reason) throws {
        try CloudPreparationProvenance.validateIntentID(intentID)
        try CloudPreparationProvenance.validateOpaque(policyDigest, field: "policyDigest", maximum: 256)
        self.episodeID = episodeID
        self.revisionID = revisionID
        self.intentID = intentID
        self.policyDigest = policyDigest
        self.reason = reason
    }
}
